-- The codediff tab a review lives in: which tab it is, its diff panes and
-- file panel, where the cursor is in review terms (path, line, side), and
-- the setup every file shown in the panes needs. The rest of fathom asks
-- here instead of calling codediff's lifecycle API itself.
local M = {}

local repo = require("fathom.repo")

-- A buffer shown in a diff pane may wait this long for codediff to register it.
M.REGISTER_WAIT_MS = 10000
M.REGISTER_POLL_MS = 25
-- Waiting for codediff to draw a new tab's first file.
M.FIRST_DRAW_DELAY_MS = 150
M.FIRST_DRAW_POLL_MS = 25
M.FIRST_DRAW_TIMEOUT_MS = 10000

---@type integer|nil the tab of the review shown now
local tab_current = nil
---@type integer|nil autocmds on the current tab's buffers
local tab_augroup = nil
---@type table<integer, true> tabs whose modified pane already got the cursor
local tabs_focused = {}

---codediff's lifecycle module; nil when codediff is not installed.
---@return table|nil
function M.lifecycle()
  local loaded, lifecycle = pcall(require, "codediff.ui.lifecycle")
  return loaded and lifecycle or nil
end

---codediff's session on `tabpage`; nil when the tab shows no diff.
---@param tabpage integer
---@return table|nil
function M.session(tabpage)
  local lifecycle = M.lifecycle()
  if not lifecycle then
    return nil
  end
  return lifecycle.get_session(tabpage)
end

---The tab of the review shown now; nil when none is.
---@return integer|nil
function M.current()
  return tab_current
end

---A path as codediff hands it over, as text: codediff from July 2026 on
---gives { relative, absolute } tables, earlier versions strings.
---@param path string|table|nil
---@return string|nil
local function path_text(path)
  local text = path
  if type(path) == "table" then
    local has_absolute = path.absolute ~= nil and path.absolute ~= ""
    text = has_absolute and path.absolute or path.relative
  end
  if text == "" then
    return nil
  end
  return text --[[@as string|nil]]
end

---A codediff path relative to the reviewed repository's root.
---@param lifecycle table
---@param tabpage integer
---@param path string|table|nil
---@return string|nil
local function path_in_review(lifecycle, tabpage, path)
  local text = path_text(path)
  if not text then
    return nil
  end
  local context = lifecycle.get_git_context(tabpage)
  local root = context and context.git_root
  if not root then
    return repo.path_clean(vim.fn.fnamemodify(text, ":."))
  end
  local absolute = vim.fn.fnamemodify(text, ":p")
  local prefix = root .. "/"
  if absolute:sub(1, #prefix) == prefix then
    return repo.path_clean(absolute:sub(#prefix + 1))
  end
  return repo.path_clean(absolute)
end

---Highlight a diff buffer by its file name. Treesitter is started directly:
---setting 'filetype' fires FileType autocmds other plugins attach with
---(markdown renderers, for one), which get in the way of fathom's floats.
---'filetype' is the fallback when the language has no parser, and only when
---it differs: setting it runs the ftplugin again, undoing the old one first.
---The buffer's own name decides. On a file switch codediff records the new
---paths before the new buffers, so `path` may be another file's; it is used
---only for a buffer without a name.
---@param buf integer|nil
---@param path string|table|nil
local function buffer_syntax_set(buf, path)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local buf_name = vim.api.nvim_buf_get_name(buf)
  local name = buf_name ~= "" and buf_name or path_text(path)
  if not name then
    return
  end
  local filetype = vim.filetype.match({ filename = name, buf = buf })
  if not filetype then
    return
  end
  local language = vim.treesitter.language.get_lang(filetype) or filetype
  if pcall(vim.treesitter.start, buf, language) then
    return
  end
  if vim.bo[buf].filetype == filetype then
    return
  end
  vim.bo[buf].filetype = filetype
end

---@param lifecycle table
---@param tabpage integer
local function buffers_syntax_set(lifecycle, tabpage)
  local buf_old, buf_new = lifecycle.get_buffers(tabpage)
  local path_old, path_new = lifecycle.get_paths(tabpage)
  buffer_syntax_set(buf_old, path_old)
  buffer_syntax_set(buf_new, path_new)
end

local function signs_refresh()
  require("fathom.ui.signs").refresh()
end

---codediff's file panel on `tabpage`, nil without one. codediff before 4.0.6
---had lifecycle.get_explorer; later ones keep it as the session's side panel.
---@param tabpage integer
---@return table|nil
function M.explorer(tabpage)
  local lifecycle = M.lifecycle()
  if lifecycle and lifecycle.get_explorer then
    return lifecycle.get_explorer(tabpage)
  end
  local panel = lifecycle and lifecycle.get_panel and lifecycle.get_panel(tabpage)
  if not panel or panel.name ~= "explorer" then
    return nil
  end
  return panel.view
end

---The old (left) and new (right) diff windows of `tabpage`, as codediff has
---them; either may be closed or nil.
---@param tabpage integer
---@return integer|nil win_old
---@return integer|nil win_new
function M.windows(tabpage)
  local lifecycle = M.lifecycle()
  if not lifecycle then
    return nil, nil
  end
  if lifecycle.get_windows then
    return lifecycle.get_windows(tabpage)
  end
  local session = lifecycle.get_session(tabpage) or {}
  return session.original_win, session.modified_win
end

---The two diff windows of `tabpage` that are open. They stay while codediff
---swaps each file's buffers through them.
---@param tabpage integer
---@return integer[]
function M.diff_windows(tabpage)
  local win_old, win_new = M.windows(tabpage)
  local windows = {}
  if win_old and vim.api.nvim_win_is_valid(win_old) then
    table.insert(windows, win_old)
  end
  if win_new and vim.api.nvim_win_is_valid(win_new) then
    table.insert(windows, win_new)
  end
  return windows
end

---@param tabpage integer
---@param buf integer
---@return boolean
local function buffer_in_diff_window(tabpage, buf)
  for _, win in ipairs(M.diff_windows(tabpage)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return true
    end
  end
  return false
end

---Call `fn` once `buf` is one of the tab's two diff buffers. On a file
---switch codediff shows the new buffers before it registers them (after the
---diff is computed), so a buffer in a diff window that is not registered yet
---is polled until it is. The wait ends when the buffer leaves the windows,
---after REGISTER_WAIT_MS, or when `alive` says false.
---@param tabpage integer
---@param buf integer
---@param fn fun(polled: boolean) polled: the buffer was registered only later
---@param alive fun(): boolean|nil
function M.when_diff_buffer(tabpage, buf, fn, alive)
  local lifecycle = M.lifecycle()
  if not lifecycle then
    return
  end
  local deadline = vim.uv.now() + M.REGISTER_WAIT_MS
  local polled = false
  local function poll()
    if alive and not alive() then
      return
    end
    if not vim.api.nvim_buf_is_valid(buf) or not lifecycle.get_session(tabpage) then
      return
    end
    local buf_old, buf_new = lifecycle.get_buffers(tabpage)
    if buf == buf_old or buf == buf_new then
      fn(polled)
      return
    end
    if vim.uv.now() > deadline or not buffer_in_diff_window(tabpage, buf) then
      return
    end
    polled = true
    vim.defer_fn(poll, M.REGISTER_POLL_MS)
  end
  poll()
end

---The repository path of an ordinary file buffer (no diff involved), for
---notes on any file; nil for scratch, special and URL-named buffers and
---files outside the cwd's repository.
---@param buf integer|nil default: the current buffer
---@return string|nil
function M.file_plain(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or name:match("^%a[%w+.-]*://") then
    return nil
  end
  return repo.path_relative(name)
end

---What the cursor is on, in review terms: the file relative to the
---repository, the line, and the side ("old" in the left pane, "new" in the
---right one and in ordinary file buffers). nil when it is on nothing a
---comment can go on.
---@return string|nil path
---@return integer|nil line
---@return "old"|"new"|nil side
function M.cursor_position()
  local buf = vim.api.nvim_get_current_buf()
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local lifecycle = M.lifecycle()
  local session = lifecycle and tab_current and lifecycle.get_session(tab_current)
  if not session then
    local file = M.file_plain(buf)
    if not file then
      return nil
    end
    return file, line, "new"
  end

  local buf_old, buf_new = lifecycle.get_buffers(tab_current)
  local path_old, path_new = lifecycle.get_paths(tab_current)
  local path, side
  if buf == buf_old then
    path, side = path_old, "old"
  elseif buf == buf_new then
    path, side = path_new, "new"
  elseif vim.api.nvim_buf_get_name(buf):match("^codediff://") then
    path = path_new or path_old
  else
    local file = M.file_plain(buf)
    if not file then
      return nil
    end
    return file, line, "new"
  end
  local file = path_in_review(lifecycle, tab_current, path)
  if not file then
    return nil
  end
  return file, line, side
end

---The lines of the last visual selection, on the file the cursor is on.
---@return string|nil path
---@return integer|nil line_first
---@return integer|nil line_last
---@return "old"|"new"|nil side
function M.visual_range()
  local line_first, line_last = vim.fn.line("'<"), vim.fn.line("'>")
  if line_first > line_last then
    line_first, line_last = line_last, line_first
  end
  local file, _, side = M.cursor_position()
  if not file then
    return nil
  end
  return file, line_first, line_last, side
end

---The current review's two diff buffers, old side first.
---@return integer|nil buf_old
---@return integer|nil buf_new
function M.buffers()
  local lifecycle = M.lifecycle()
  if not lifecycle or not tab_current then
    return nil, nil
  end
  return lifecycle.get_buffers(tab_current)
end

---The current review's two file paths, relative to the repository.
---@return string|nil path_old
---@return string|nil path_new
function M.paths()
  local lifecycle = M.lifecycle()
  if not lifecycle or not tab_current then
    return nil, nil
  end
  local path_old, path_new = lifecycle.get_paths(tab_current)
  return path_in_review(lifecycle, tab_current, path_old), path_in_review(lifecycle, tab_current, path_new)
end

---Put the cursor at the first change of the file in the current pane.
function M.hunk_first_jump()
  local lifecycle = M.lifecycle()
  if not lifecycle then
    return
  end
  local tabpage = vim.api.nvim_get_current_tabpage()
  local session = lifecycle.get_session(tabpage)
  local changes = session and session.stored_diff_result and session.stored_diff_result.changes
  if not changes or #changes == 0 then
    return
  end
  local buf_old, buf_new = lifecycle.get_buffers(tabpage)
  local buf = vim.api.nvim_get_current_buf()
  local change = changes[1]
  local line
  if buf == buf_old then
    line = change.original.start_line
  elseif buf == buf_new then
    line = change.modified.start_line
  end
  if not line then
    return -- the file panel, or a float
  end
  pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
end

---Give the modified (right) pane the cursor, unless a float has it.
---@param lifecycle table
---@param tabpage integer
function M.pane_modified_focus(lifecycle, tabpage)
  if vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).relative ~= "" then
    return
  end
  local session = lifecycle.get_session(tabpage)
  local win = session and session.modified_win
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.api.nvim_set_current_win(win)
end

---Call `fn` once codediff has drawn the tab's first file (its diff stored,
---nothing loading). codediff gives the cursor back to the window that was
---current when a file started loading, so focusing the pane any earlier is
---undone once git answers. Runs `fn` anyway after FIRST_DRAW_TIMEOUT_MS
---(say, there is no file to draw); never once the tab's diff is gone.
---@param tabpage integer
---@param fn fun()
function M.when_first_drawn(tabpage, fn)
  local deadline = vim.uv.now() + M.FIRST_DRAW_TIMEOUT_MS
  local function poll()
    local session = M.session(tabpage)
    if not session then
      return
    end
    local loading = type(session.refresh) == "table" and session.refresh.loading == true
    local drawn = session.stored_diff_result ~= nil and not loading
    if drawn or vim.uv.now() > deadline then
      fn()
      return
    end
    vim.defer_fn(poll, M.FIRST_DRAW_POLL_MS)
  end
  vim.defer_fn(poll, M.FIRST_DRAW_DELAY_MS)
end

---A new file in the panes of `tabpage`: highlight its buffers and draw the
---drafts and threads on it.
---@param tabpage integer
function M.file_changed(tabpage)
  tab_current = tabpage
  local lifecycle = M.lifecycle()
  if not lifecycle then
    return
  end
  buffers_syntax_set(lifecycle, tabpage)
  vim.defer_fn(signs_refresh, 50)
end

---Take `tabpage` as the review's tab: highlight its buffers, redraw the
---signs whenever a diff buffer shows up, and, the first time only, give the
---modified pane the cursor once the first file is drawn. codediff opens the
---tab again (CodeDiffOpen) on file switches; taking the cursor then would
---pull it out of the file panel.
---@param tabpage integer
function M.session_attach(tabpage)
  tab_current = tabpage
  local lifecycle = M.lifecycle()
  if not lifecycle then
    return
  end
  buffers_syntax_set(lifecycle, tabpage)

  if tab_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, tab_augroup)
  end
  local augroup = vim.api.nvim_create_augroup("fathom_diff_tab", { clear = true })
  tab_augroup = augroup
  local function attached()
    return tab_augroup == augroup and tab_current == tabpage
  end
  -- A new file's buffers are registered after they show; the file-select
  -- handler may have run on the previous file's, so set them up once they are.
  vim.api.nvim_create_autocmd({ "BufEnter", "BufWinEnter" }, {
    group = augroup,
    callback = function(event)
      if tab_current ~= tabpage or vim.api.nvim_get_current_tabpage() ~= tabpage then
        return
      end
      M.when_diff_buffer(tabpage, event.buf, function(polled)
        if polled then
          M.file_changed(tabpage)
          return
        end
        signs_refresh()
      end, attached)
    end,
  })
  vim.defer_fn(signs_refresh, 100)

  if tabs_focused[tabpage] then
    return
  end
  tabs_focused[tabpage] = true
  M.when_first_drawn(tabpage, function()
    -- When git answered late, the setup above ran on placeholder buffers.
    if tab_current == tabpage then
      M.file_changed(tabpage)
      require("fathom.keymaps").setup(tabpage)
    end
    M.pane_modified_focus(lifecycle, tabpage)
  end)
end

---Let the review's tab go: its autocmds and keys.
function M.session_detach()
  if tab_current then
    tabs_focused[tab_current] = nil
  end
  tab_current = nil
  if tab_augroup then
    pcall(vim.api.nvim_del_augroup_by_id, tab_augroup)
    tab_augroup = nil
  end
  require("fathom.keymaps").teardown()
end

---Set fathom up on the current tab when codediff shows a diff there: start
---the local review it was opened for, then the buffer setup, the keys and
---the file panel.
function M.attach_current()
  local tabpage = vim.api.nvim_get_current_tabpage()
  if not M.session(tabpage) then
    return
  end
  local review_local = require("fathom.review_local")
  local pending = review_local.pending
  local tab_is_new = pending and not (pending.tabs_before and pending.tabs_before[tabpage])
  if pending and tab_is_new and not review_local.session then
    review_local.pending = nil
    if vim.uv.now() - pending.at < review_local.PENDING_TIMEOUT_MS then
      review_local.session_start(tabpage, pending)
    end
  end
  M.session_attach(tabpage)
  require("fathom.keymaps").setup(tabpage)
  require("fathom.ui.panel").attach(tabpage)
end

---A file picked in the panel of the current tab: set up its buffers and
---keys, and leave the cursor where it is.
function M.file_select_current()
  local tabpage = vim.api.nvim_get_current_tabpage()
  if not M.session(tabpage) then
    return
  end
  M.file_changed(tabpage)
  require("fathom.keymaps").setup(tabpage)
end

---Some tab closed: let the review go only when its own tab is the one gone.
function M.tab_closed()
  if tab_current and vim.api.nvim_tabpage_is_valid(tab_current) and M.session(tab_current) then
    return
  end
  M.session_detach()
end

return M
