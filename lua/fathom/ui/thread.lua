-- The thread view (<leader>vt in a PR review): the thread or draft on the
-- cursor line in a float anchored under the line, or above it near the
-- bottom of the window. The thread's state in the title; each comment with
-- its @author and time, your drafts labelled "draft, sent with the review",
-- comments apart by a dashed rule; a resolved thread dimmed. Keys inside:
-- r replies (a reply draft, sent with the review; on a thread that has your
-- reply draft, r edits that draft instead), e edits your draft,
-- ]n / [n move it to the next or previous thread, q closes.
--
-- render() and placement() are plain data in, data out; reply_add and
-- draft_edit change the review file and are tested directly. Nothing here
-- waits on the network.
local M = {}

local frame = require("fathom.ui.frame")
local signs = require("fathom.ui.signs")

M.WIDTH_MAX = 76
M.HEIGHT_MAX = 14
M.COL = 6

local PAD = 1

---@param msg string
---@param level integer|nil
local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

M.FOOTER = {
  { " r ", "FathomKey" }, { "reply  ", "FathomMuted" },
  { "e ", "FathomKey" }, { "edit draft  ", "FathomMuted" },
  { "]n [n ", "FathomKey" }, { "next, previous  ", "FathomMuted" },
  { "q ", "FathomKey" }, { "close ", "FathomMuted" },
}

-- Drawing -----------------------------------------------------------------------

---The float's title: the state's sign, where, and the state.
---@param item fathom.ThreadItem
---@return { [1]: string, [2]: string }[]
function M.title(item)
  local sign = signs.SIGNS[item.state] or signs.SIGNS.open
  local where
  if item.file then
    where = "file"
  elseif item.line_end > item.line then
    where = string.format("lines %d–%d", item.line, item.line_end)
  else
    where = "line " .. item.line
  end
  return { { " " .. sign.text .. " ", sign.hl }, { where .. "  " .. sign.label .. " ", "FathomMuted" } }
end

---@class fathom.ThreadCanvas: fathom.Canvas
---@field entries { first: integer, last: integer, entry: fathom.ThreadEntry }[] 0-based rows of each comment

---The thread's comments as the float shows them.
---@param item fathom.ThreadItem
---@param width integer
---@param opts { viewer: string|nil, now: integer|nil }|nil
---@return fathom.ThreadCanvas
function M.render(item, width, opts)
  opts = opts or {}
  local now = opts.now or os.time()
  local canvas = frame.canvas_new()
  ---@cast canvas fathom.ThreadCanvas
  canvas.entries = {}
  local pad = { frame.spaces(PAD), nil }
  local text_width = math.max(10, width - PAD * 2)
  local resolved = item.state == "resolved"
  for index, entry in ipairs(signs.item_entries(item, opts.viewer)) do
    if index > 1 then
      canvas.line({ pad, { string.rep("╌", text_width), "FathomFaint" } })
    end
    local left = "@" .. entry.author
    local label = entry.type and ("  " .. entry.type) or ""
    local right = entry.draft and "draft, sent with the review" or signs.when_text(entry.created_at, now)
    local gap = text_width - frame.text_width(left) - frame.text_width(label) - frame.text_width(right)
    if gap < 2 then
      right = ""
      gap = text_width - frame.text_width(left) - frame.text_width(label)
    end
    local head = { pad, { left, entry.draft and "FathomDraftAuthor" or "FathomAuthor" } }
    if entry.type then
      table.insert(head, { label, "FathomType" .. entry.type:sub(1, 1):upper() .. entry.type:sub(2) })
    end
    table.insert(head, { frame.spaces(gap), nil })
    table.insert(head, { right, "FathomMuted" })
    local first = canvas.line(head)
    local wrapped = frame.text_wrap(entry.body, text_width)
    for _, text in ipairs(wrapped) do
      canvas.line({ pad, { text, resolved and "FathomMuted" or nil } })
    end
    table.insert(canvas.entries, { first = first, last = #canvas.lines - 1, entry = entry })
  end
  return canvas
end

---Where the float goes: under the line when it fits below, else above when
---it fits there, else on the side with more room, shortened to fit.
---@param winline integer the line's screen row in its window, 1-based
---@param win_height integer
---@param content_height integer the float's lines
---@return "below"|"above" side
---@return integer height
function M.placement(winline, win_height, content_height)
  local height = math.max(1, math.min(content_height, M.HEIGHT_MAX))
  local room_below = win_height - winline - 2 -- the borders
  local room_above = winline - 1 - 2
  if height <= room_below then
    return "below", height
  end
  if height <= room_above then
    return "above", height
  end
  if room_above > room_below then
    return "above", math.max(1, room_above)
  end
  return "below", math.max(1, room_below)
end

-- The review file ----------------------------------------------------------------

---Load the PR's review file, or start one for the session. A file that
---cannot be read is not replaced.
---@param session FathomPrSession
---@return fathom.Review|nil
---@return string|nil err
local function review_load_or_new(session)
  local core_review = require("fathom.core.review")
  local saved, err = core_review.review_load_pr(session.repo.slug, session.number)
  if err then
    return nil, err
  end
  if saved then
    return saved
  end
  return core_review.review_new({
    repo = session.repo.slug,
    pr = session.number,
    commit = session.pr_oid,
    base = session.base,
    head = session.head,
  })
end

---Your reply draft on a GitHub thread, from the review file; the last one
---when an older file holds several. nil when there is none (or no file).
---@param review fathom.Review|nil
---@param thread_id string
---@return fathom.Draft|nil
local function reply_draft_of(review, thread_id)
  if type(review) ~= "table" or type(review.drafts) ~= "table" then
    return nil
  end
  for index = #review.drafts, 1, -1 do
    local draft = review.drafts[index]
    if draft.reply_to == thread_id then
      return draft
    end
  end
  return nil
end

---Your reply draft on the thread `thread_id`, kept in the PR's review file;
---nil when there is none or the file cannot be read.
---@param session FathomPrSession
---@param thread_id string
---@return fathom.Draft|nil
function M.reply_draft_find(session, thread_id)
  if type(thread_id) ~= "string" or thread_id == "" then
    return nil
  end
  local saved = require("fathom.core.review").review_load_pr(session.repo.slug, session.number)
  return reply_draft_of(saved, thread_id)
end

---Add a reply draft to a GitHub thread: a core draft with `reply_to`, kept in
---the review file (the comment store cannot hold replies). It is sent with
---the review. One per thread: a second is refused (r edits the first).
---@param session FathomPrSession
---@param thread_id string
---@param body string
---@param now integer|nil
---@return fathom.Draft|nil
---@return string|nil err
function M.reply_add(session, thread_id, body, now)
  if type(thread_id) ~= "string" or thread_id == "" then
    return nil, "no thread to reply to"
  end
  if type(body) ~= "string" or vim.trim(body) == "" then
    return nil, "a reply needs text"
  end
  local review, err = review_load_or_new(session)
  if not review then
    return nil, err
  end
  if reply_draft_of(review, thread_id) then
    return nil, "you have a reply draft on this thread; r edits it"
  end
  local core_review = require("fathom.core.review")
  local draft, add_err = core_review.review_draft_add(review, { type = "note", reply_to = thread_id, body = vim.trim(body) }, now)
  if not draft then
    return nil, add_err
  end
  local ok, save_err = core_review.review_save(review)
  if not ok then
    return nil, save_err
  end
  return draft
end

---Change the text of a draft kept in the review file (a reply); empty text
---deletes it.
---@param session FathomPrSession
---@param id string
---@param body string
---@param now integer|nil
---@return "edited"|"deleted"|nil
---@return string|nil err
function M.draft_edit(session, id, body, now)
  local core_review = require("fathom.core.review")
  local review, err = core_review.review_load_pr(session.repo.slug, session.number)
  if not review then
    return nil, err or "no review file"
  end
  local result
  if type(body) ~= "string" or vim.trim(body) == "" then
    local ok, delete_err = core_review.review_draft_delete(review, id, now)
    if not ok then
      return nil, delete_err
    end
    result = "deleted"
  else
    local ok, edit_err = core_review.review_draft_edit(review, id, { body = vim.trim(body) }, now)
    if not ok then
      return nil, edit_err
    end
    result = "edited"
  end
  local saved, save_err = core_review.review_save(review)
  if not saved then
    return nil, save_err
  end
  return result
end

-- The float -----------------------------------------------------------------------

---@class fathom.ThreadView
---@field win integer
---@field buf integer
---@field item fathom.ThreadItem
---@field code_win integer
---@field entries { first: integer, last: integer, entry: fathom.ThreadEntry }[]
---@field side "below"|"above"

---@type fathom.ThreadView|nil
local view = nil

---@return fathom.ThreadView|nil
function M._view()
  if view and vim.api.nvim_win_is_valid(view.win) then
    return view
  end
  return nil
end

---Is the float open?
---@return boolean
function M.is_open()
  return M._view() ~= nil
end

function M.close()
  local current = view
  view = nil
  if current and vim.api.nvim_win_is_valid(current.win) then
    pcall(vim.api.nvim_win_close, current.win, true)
  end
end

---@type fun(item: fathom.ThreadItem, code_win: integer|nil, line: integer|nil)
local show

---The item with `key` as the session's snapshot and drafts have it now.
---@param key string
---@return fathom.ThreadItem|nil
local function item_fresh(key)
  local items = signs.session_items(require("fathom.pr").session)
  for _, item in ipairs(items) do
    if item.key == key then
      return item
    end
  end
  return nil
end

---Draw again after a draft changed, and show the item again when it is
---still there.
---@param key string|nil
---@param code_win integer|nil
local function after_change(key, code_win)
  pcall(function()
    require("fathom.marks").refresh()
  end)
  if not key then
    return
  end
  local item = item_fresh(key)
  if item and code_win and vim.api.nvim_win_is_valid(code_win) then
    vim.api.nvim_set_current_win(code_win)
    show(item, code_win)
  end
end

---Write text in a float: :wq saves (`on_save(text)`), :q! cancels.
---@param opts { title: string, text: string|nil, name: string }
---@param on_save fun(text: string)
---@return integer win
function M.compose(opts, on_save)
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, opts.name)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  if opts.text and opts.text ~= "" then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(opts.text, "\n", { plain = true }))
  end
  vim.bo[buf].modified = false
  local width = math.max(20, math.min(M.WIDTH_MAX, vim.o.columns - 8))
  local height = 8
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    border = "rounded",
    title = { { " " .. opts.title .. " ", "FloatTitle" } },
    footer = { { " :wq ", "FathomKey" }, { "saves  ", "FathomMuted" }, { ":q! ", "FathomKey" }, { "cancels ", "FathomMuted" } },
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
      vim.bo[buf].modified = false
      -- After :wq's quit, or at once for :w.
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, true)
        end
        on_save(text)
      end)
    end,
  })
  if not opts.text or opts.text == "" then
    vim.cmd("startinsert")
  end
  return win
end

---Reply to the thread the float shows (r), or edit your reply draft on it
---when there is one.
---@param current fathom.ThreadView
local function reply(current)
  local session = require("fathom.pr").session
  local item = current.item
  if not session then
    return
  end
  if item.kind ~= "thread" then
    notify("This is a draft of yours, not a GitHub thread; e edits it", vim.log.levels.WARN)
    return
  end
  local existing = M.reply_draft_find(session, item.thread.id)
  if existing then
    local code_win, key = current.code_win, item.key
    M.close()
    M.draft_open(existing, key, code_win)
    return
  end
  if item.thread.can_reply == false then
    notify("GitHub does not let you reply to this thread", vim.log.levels.WARN)
    return
  end
  local first = item.comments[1]
  local author = first and first.author or nil
  local code_win, key = current.code_win, item.key
  M.close()
  M.compose({
    title = author and ("Reply to @" .. author) or "Reply",
    name = string.format("fathom://pr-%d/reply/%s", session.number, item.thread.id),
  }, function(text)
    if vim.trim(text) == "" then
      after_change(key, code_win)
      return
    end
    local draft, err = M.reply_add(session, item.thread.id, text)
    if not draft then
      notify("Could not save the reply: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    notify("Reply saved; it is sent with the review")
    after_change(key, code_win)
  end)
end

---Edit one of your drafts: one from the comment store in the comment popup,
---one only the review file holds (a reply) in the compose float.
---@param draft fathom.Draft
---@param key string|nil the item to show again afterwards
---@param code_win integer|nil
function M.draft_open(draft, key, code_win)
  local session = require("fathom.pr").session
  if not session then
    return
  end
  if draft.source == "store" and draft.store_id then
    local store = require("fathom.store")
    store.load()
    local comment = store.get(draft.store_id)
    if not comment then
      notify("That draft is gone", vim.log.levels.WARN)
      return
    end
    require("fathom.popup").open(comment.type, comment.text, function(new_type, text)
      if new_type and text then
        store.update(comment.id, text, new_type)
        after_change(key, code_win)
      end
    end)
    return
  end
  M.compose({
    title = draft.reply_to and "Edit reply" or "Edit draft",
    text = draft.body,
    name = string.format("fathom://pr-%d/draft/%s", session.number, draft.id),
  }, function(text)
    local result, err = M.draft_edit(session, draft.id, text)
    if not result then
      notify("Could not save the draft: " .. tostring(err), vim.log.levels.WARN)
      return
    end
    if result == "deleted" then
      notify("Draft deleted")
    end
    after_change(key, code_win)
  end)
end

---The draft e edits in the float: the one under the cursor, else the item's
---last draft.
---@param current fathom.ThreadView
---@return fathom.Draft|nil
local function draft_under_cursor(current)
  local row = vim.api.nvim_win_get_cursor(current.win)[1] - 1
  for _, span in ipairs(current.entries) do
    if row >= span.first and row <= span.last and span.entry.draft then
      return span.entry.draft
    end
  end
  local drafts = current.item.drafts
  return drafts[#drafts]
end

---@param current fathom.ThreadView
local function edit(current)
  local draft = draft_under_cursor(current)
  if not draft then
    notify("No draft of yours here; r replies", vim.log.levels.WARN)
    return
  end
  local key, code_win = current.item.key, current.code_win
  M.close()
  M.draft_open(draft, key, code_win)
end

---]n / [n: the next or previous draft or thread, from the one shown when the
---float is open.
---@param delta integer
---@return boolean handled false outside a PR review
function M.navigate(delta)
  local session = require("fathom.pr").session
  if not session then
    return false
  end
  local current = M._view()
  local from_float = current ~= nil and vim.api.nvim_get_current_win() == current.win
  if current and vim.api.nvim_win_is_valid(current.code_win) then
    vim.api.nvim_set_current_win(current.code_win)
  end
  local moved = signs.jump(delta, current and current.item.key or nil, function(target)
    if current then
      show(target, vim.api.nvim_get_current_win())
    end
  end)
  if not moved and from_float and vim.api.nvim_win_is_valid(current.win) then
    -- Nothing further: stay in the float.
    vim.api.nvim_set_current_win(current.win)
  end
  return true
end

---@param item fathom.ThreadItem
---@param code_win integer|nil the diff window; the current one when nil
---@param line integer|nil the line to anchor under; the cursor's when it is on the item, else the item's first
show = function(item, code_win, line)
  M.close()
  code_win = code_win or vim.api.nvim_get_current_win()
  if not vim.api.nvim_win_is_valid(code_win) then
    return
  end
  frame.highlights_setup()
  local session = require("fathom.pr").session
  local viewer = session and type(session.snapshot) == "table" and session.snapshot.viewer or nil
  if not line then
    local cursor = vim.api.nvim_win_get_cursor(code_win)[1]
    line = (cursor >= item.line and cursor <= item.line_end) and cursor or item.line
  end
  local code_width = vim.api.nvim_win_get_width(code_win)
  -- Wide enough for the footer's keys, even past a narrow pane's edge.
  local footer_width = 0
  for _, chunk in ipairs(M.FOOTER) do
    footer_width = footer_width + frame.text_width(chunk[1])
  end
  local width = math.max(footer_width + 2, math.min(M.WIDTH_MAX, code_width - M.COL - 4))
  width = math.min(width, math.max(20, vim.o.columns - 4))
  local canvas = M.render(item, width, { viewer = viewer })
  local winline = vim.api.nvim_win_call(code_win, function()
    local ok, pos = pcall(vim.fn.screenpos, code_win, line, 1)
    local top = vim.fn.win_screenpos(code_win)[1]
    if ok and pos.row > 0 then
      return pos.row - top + 1
    end
    return vim.fn.winline()
  end)
  local side, height = M.placement(winline, vim.api.nvim_win_get_height(code_win), #canvas.lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  frame.canvas_paint(buf, canvas)
  vim.bo[buf].filetype = "fathom_thread"
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "win",
    win = code_win,
    bufpos = { line - 1, 0 },
    anchor = side == "below" and "NW" or "SW",
    row = side == "below" and 1 or 0,
    col = M.COL,
    width = width,
    height = height,
    border = "rounded",
    title = M.title(item),
    footer = M.FOOTER,
    footer_pos = "right",
    zindex = 50,
  })
  local wo = vim.wo[win]
  wo.wrap = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.foldcolumn = "0"
  wo.cursorline = false
  wo.fillchars = "eob: "
  wo.winhighlight = "Normal:NormalFloat"
  view = { win = win, buf = buf, item = item, code_win = code_win, entries = canvas.entries, side = side }
  local current = view

  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true })
  end
  map("q", M.close)
  map("<Esc>", M.close)
  map("r", function()
    reply(current)
  end)
  map("e", function()
    edit(current)
  end)
  local keymaps = require("fathom.config").get().keymaps or {}
  local function keys(value, fallback)
    if type(value) == "string" and value ~= "" then
      return { value }
    end
    if type(value) == "table" then
      return value
    end
    return { fallback }
  end
  for _, lhs in ipairs(keys(keymaps.next_comment, "]n")) do
    map(lhs, function()
      M.navigate(1)
    end)
  end
  for _, lhs in ipairs(keys(keymaps.prev_comment, "[n")) do
    map(lhs, function()
      M.navigate(-1)
    end)
  end
end
M.show = show

---<leader>vt: open the float for the thread or draft on the cursor line.
function M.open()
  local session = require("fathom.pr").session
  if not session then
    notify("Not in a pull request review", vim.log.levels.WARN)
    return
  end
  local position = signs.cursor_position()
  if not position.path then
    notify("Put the cursor on a line of the diff first", vim.log.levels.WARN)
    return
  end
  local items = signs.session_items(session)
  local here = signs.items_at(items, position.path, position.side, position.line)
  if #here == 0 then
    notify("No thread or draft on this line; ]n goes to the next one")
    return
  end
  show(here[1], vim.api.nvim_get_current_win(), position.line)
end

---e in the diff: a draft in the comment store on the cursor line through the
---comment popup as before; else, in a PR review, a reply (or another draft
---only the review file holds) on a thread on the line.
function M.edit_at_cursor()
  local session = require("fathom.pr").session
  if session then
    local hooks = require("fathom.hooks")
    local store = require("fathom.store")
    local file, line, side = hooks.get_cursor_position()
    store.load()
    local in_store = file and line and (store.get_at_line(file, line, side) or (line == 1 and store.get_file_comment(file)))
    if file and line and not in_store then
      local position = signs.cursor_position()
      for _, item in ipairs(signs.items_at(signs.session_items(session), position.path, position.side, position.line)) do
        for index = #item.drafts, 1, -1 do
          local draft = item.drafts[index]
          if draft.source ~= "store" then
            M.draft_open(draft, item.key, vim.api.nvim_get_current_win())
            return
          end
        end
      end
    end
  end
  require("fathom.comments").edit_at_cursor()
end

return M
