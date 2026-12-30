-- Drafts and threads in the diff: signs (and, with ui.virtual_text, virtual
-- lines) for your drafts, in PR and local reviews, and for GitHub's review
-- threads from a PR's cached snapshot, on codediff's buffers and on ordinary
-- file buffers (notes). The review file and the snapshot are the source of
-- truth: everything here is drawn again from them whenever codediff
-- (re)creates its buffers or they change. Lines are stored on one version of
-- the file and drawn where that version's lines are in the buffer
-- (items_placed, line_map.lua). The one thing read back is where a note's
-- lines went after its file was edited and written (sync_positions), for
-- working-tree reviews only.
--
-- The item functions (items_*, nav_*, item_*, pad_*) are plain data in, data
-- out, and tested directly; refresh() draws them. Nothing here waits on the
-- network.
local M = {}

local ns = vim.api.nvim_create_namespace("fathom_threads")
local ns_padding = vim.api.nvim_create_namespace("fathom_padding")
local line_map = require("fathom.line_map")

M.namespace = ns
M.namespace_padding = ns_padding

-- What a draft is called under its author in a PR review, and in a local one.
M.DRAFT_LABEL_PR = "draft, sent with the review"
M.DRAFT_LABEL_LOCAL = "draft"

---@class fathom.ThreadSign
---@field text string
---@field hl string
---@field label string

---@type table<string, fathom.ThreadSign>
M.SIGNS = {
  open = { text = "◆", hl = "FathomSignOpen", label = "open" },
  draft = { text = "●", hl = "FathomSignDraft", label = "your draft" },
  resolved = { text = "◇", hl = "FathomSignResolved", label = "resolved" },
  outdated = { text = "◌", hl = "FathomSignOutdated", label = "outdated" },
}

M.VIRT_WIDTH_MAX = 80

---@class fathom.ThreadItem
---@field kind "thread"|"draft" a GitHub thread (with your replies to it), or a draft of yours on its own lines
---@field key string unique among the items: "t:<thread id>" or "d:<draft id>"
---@field path string
---@field side "LEFT"|"RIGHT"
---@field line integer first line, 1-based
---@field line_end integer last line
---@field file boolean a file-level thread or draft, drawn on line 1
---@field rev string|nil the commit its lines are of, or "WORKTREE"; nil when not known
---@field at integer|nil first buffer line it is on, once placed (items_placed); its own line until then
---@field at_end integer|nil
---@field state "draft"|"open"|"resolved"|"outdated"
---@field thread fathom.CacheThread|nil the thread, for kind "thread"
---@field comments table[] the thread's comments GitHub shows (pending ones left out)
---@field drafts fathom.Draft[] the draft itself (kind "draft"), or your reply drafts to the thread

---@param value any
---@return boolean
local function string_nonempty(value)
  return type(value) == "string" and value ~= ""
end

---@param value any
---@return integer|nil
local function line_number(value)
  if type(value) ~= "number" or value < 1 or value ~= math.floor(value) then
    return nil
  end
  return value
end

---Where a thread sits: its lines on the PR head, or for an outdated thread
---(GitHub drops `line`) the lines it was made on. nil lines make it a
---file-level thread.
---@param thread table
---@return { line: integer|nil, line_end: integer|nil, side: "LEFT"|"RIGHT" }
function M.thread_location(thread)
  local side = thread.side == "LEFT" and "LEFT" or "RIGHT"
  local last = line_number(thread.line)
  local first = line_number(thread.start_line)
  if not last then
    last = line_number(thread.original_line)
    first = line_number(thread.original_start_line)
  end
  if not last then
    return { side = side }
  end
  if not first or first > last then
    first = last
  end
  return { line = first, line_end = last, side = side }
end

---A thread's state: resolved, outdated, or open. A resolved thread reads as
---resolved even when outdated: nothing more is asked of it.
---@param thread table
---@return "open"|"resolved"|"outdated"
function M.thread_state(thread)
  if thread.resolved == true then
    return "resolved"
  end
  if thread.outdated == true then
    return "outdated"
  end
  return "open"
end

---A draft's state: outdated when marked so, or anchored off the review's
---commit; your draft otherwise.
---@param draft fathom.Draft
---@param commit string|nil the review's commit
---@return "draft"|"outdated"
function M.draft_state(draft, commit)
  if draft.outdated then
    return "outdated"
  end
  if commit and draft.anchor and draft.anchor.commit and draft.anchor.commit ~= commit then
    return "outdated"
  end
  return "draft"
end

---The buffer lines an item is on; its own lines before it is placed.
---@param item fathom.ThreadItem
---@return integer first
---@return integer last
local function item_at(item)
  return item.at or item.line, item.at_end or item.at or item.line_end
end

local SIDE_RANK = { RIGHT = 0, LEFT = 1 }
local KIND_RANK = { thread = 0, draft = 1 }

---@param a fathom.ThreadItem
---@param b fathom.ThreadItem
---@return boolean
local function item_less(a, b)
  local a_line, b_line = item_at(a), item_at(b)
  if a_line ~= b_line then
    return a_line < b_line
  end
  if a.side ~= b.side then
    return SIDE_RANK[a.side] < SIDE_RANK[b.side]
  end
  if a.kind ~= b.kind then
    return KIND_RANK[a.kind] < KIND_RANK[b.kind]
  end
  return a.key < b.key
end

---Every thread and draft to draw, from a snapshot and the review's drafts.
---Threads come from `snapshot.threads`: comments still pending (your own
---unsubmitted review) are left out, and a thread with nothing else is
---skipped. A reply draft goes into its thread; one whose thread is not in
---the snapshot is drawn only if it has an anchor of its own. A draft
---without an anchor or a reply is skipped. Sorted by path, then line.
---@param snapshot table|nil the PR's cache
---@param drafts fathom.Draft[]|nil
---@param opts { commit: string|nil, old_side_other: boolean|nil }|nil commit: the review's, for outdated drafts; old_side_other: the old side is not GitHub's, so its threads' old-side lines mean nothing here and they show as file threads
---@return fathom.ThreadItem[]
function M.items_build(snapshot, drafts, opts)
  local commit = opts and opts.commit or nil
  local old_side_other = opts ~= nil and opts.old_side_other == true
  local items = {}
  local threads_by_id = {}
  local threads = type(snapshot) == "table" and type(snapshot.threads) == "table" and snapshot.threads or {}
  for _, thread in ipairs(threads) do
    if type(thread) == "table" and string_nonempty(thread.id) and string_nonempty(thread.path) and not threads_by_id[thread.id] then
      local comments = {}
      for _, comment in ipairs(type(thread.comments) == "table" and thread.comments or {}) do
        if type(comment) == "table" and comment.state ~= "PENDING" then
          table.insert(comments, comment)
        end
      end
      if #comments > 0 then
        local where = M.thread_location(thread)
        if old_side_other and where.side == "LEFT" then
          where = { side = "LEFT" }
        end
        ---@type fathom.ThreadItem
        local item = {
          kind = "thread",
          key = "t:" .. thread.id,
          path = thread.path,
          side = where.side,
          line = where.line or 1,
          line_end = where.line_end or where.line or 1,
          file = where.line == nil,
          -- An outdated thread's lines are of the commit it was made on,
          -- which the snapshot does not name.
          rev = line_number(thread.line) and where.side == "RIGHT" and string_nonempty(snapshot.head_oid) and snapshot.head_oid or nil,
          state = M.thread_state(thread),
          thread = thread,
          comments = comments,
          drafts = {},
        }
        threads_by_id[thread.id] = item
        table.insert(items, item)
      end
    end
  end

  for _, draft in ipairs(type(drafts) == "table" and drafts or {}) do
    local reply_item = string_nonempty(draft.reply_to) and threads_by_id[draft.reply_to] or nil
    local anchor = draft.anchor
    if reply_item then
      table.insert(reply_item.drafts, draft)
    elseif type(anchor) == "table" and string_nonempty(anchor.path) and string_nonempty(draft.id) then
      local line = line_number(anchor.line)
      local line_end = line_number(anchor.line_end)
      table.insert(items, {
        kind = "draft",
        key = "d:" .. draft.id,
        path = anchor.path,
        side = anchor.side == "LEFT" and "LEFT" or "RIGHT",
        line = line or 1,
        line_end = (line and line_end and line_end >= line) and line_end or line or 1,
        file = line == nil,
        rev = anchor.commit or commit,
        state = M.draft_state(draft, commit),
        comments = {},
        drafts = { draft },
      })
    end
  end

  table.sort(items, function(a, b)
    if a.path ~= b.path then
      return a.path < b.path
    end
    return item_less(a, b)
  end)
  return items
end

---The items on `line` of `path` on `side`, threads first.
---@param items fathom.ThreadItem[]
---@param path string
---@param side "LEFT"|"RIGHT"
---@param line integer
---@return fathom.ThreadItem[]
function M.items_at(items, path, side, line)
  local out = {}
  for _, item in ipairs(items) do
    local first, last = item_at(item)
    if item.path == path and item.side == side and line >= first and line <= last then
      table.insert(out, item)
    end
  end
  return out
end

---The items of one file and side.
---@param items fathom.ThreadItem[]
---@param path string
---@param side "LEFT"|"RIGHT"
---@return fathom.ThreadItem[]
function M.items_of(items, path, side)
  return vim.tbl_filter(function(item)
    return item.path == path and item.side == side
  end, items)
end

---The items in the order ]n walks them: files in file-panel order, then by
---line within a file. Items on files not in `file_order` are left out (they
---cannot be opened in the diff); with no `file_order`, files by path.
---@param items fathom.ThreadItem[]
---@param file_order string[]|nil paths as the file panel lists them
---@return fathom.ThreadItem[] ordered, each with `file_index`
function M.nav_order(items, file_order)
  local index_of = {}
  if file_order then
    for index, path in ipairs(file_order) do
      if index_of[path] == nil then
        index_of[path] = index
      end
    end
  end
  local ordered = {}
  local paths = {}
  for _, item in ipairs(items) do
    if not file_order or index_of[item.path] then
      table.insert(ordered, item)
      paths[item.path] = true
    end
  end
  if not file_order then
    local sorted = vim.tbl_keys(paths)
    table.sort(sorted)
    for index, path in ipairs(sorted) do
      index_of[path] = index
    end
  end
  local entries = {}
  for _, item in ipairs(ordered) do
    table.insert(entries, { item = item, file_index = index_of[item.path] })
  end
  table.sort(entries, function(a, b)
    if a.file_index ~= b.file_index then
      return a.file_index < b.file_index
    end
    return item_less(a.item, b.item)
  end)
  local out = {}
  for _, entry in ipairs(entries) do
    table.insert(out, entry.item)
  end
  return out, index_of
end

---The next (delta 1) or previous (delta -1) item from `position`, in
---`ordered` (see nav_order). From an item (`current_key`, e.g. the one the
---thread float shows) it is the item's neighbour, so two items on one line
---are both reached; from a cursor it is the first item past the cursor's
---file, line and side. nil at either end.
---@param ordered fathom.ThreadItem[]
---@param file_order string[]|nil
---@param position { path: string|nil, side: "LEFT"|"RIGHT"|nil, line: integer|nil }
---@param delta integer 1 or -1
---@param current_key string|nil
---@return fathom.ThreadItem|nil
function M.nav_target(ordered, file_order, position, delta, current_key)
  if #ordered == 0 then
    return nil
  end
  local step = delta < 0 and -1 or 1
  if current_key then
    for index, item in ipairs(ordered) do
      if item.key == current_key then
        return ordered[index + step]
      end
    end
  end
  local index_of = {}
  if file_order then
    for index, path in ipairs(file_order) do
      if index_of[path] == nil then
        index_of[path] = index
      end
    end
  else
    local paths = {}
    for _, item in ipairs(ordered) do
      paths[item.path] = true
    end
    local sorted = vim.tbl_keys(paths)
    table.sort(sorted)
    for index, path in ipairs(sorted) do
      index_of[path] = index
    end
  end
  local here_file = position.path and index_of[position.path] or nil
  if not here_file then
    -- Not on a file of the review: start from either end.
    return step > 0 and ordered[1] or ordered[#ordered]
  end
  local here = { here_file, position.line or 0, SIDE_RANK[position.side or "RIGHT"] or 0 }
  ---@param item fathom.ThreadItem
  ---@return integer -1, 0 or 1: the item before, at, or after the position
  local function compare(item)
    local key = { index_of[item.path], (item_at(item)), SIDE_RANK[item.side] }
    for i = 1, 3 do
      if key[i] ~= here[i] then
        return key[i] < here[i] and -1 or 1
      end
    end
    return 0
  end
  if step > 0 then
    for _, item in ipairs(ordered) do
      if compare(item) > 0 then
        return item
      end
    end
    return nil
  end
  for index = #ordered, 1, -1 do
    if compare(ordered[index]) < 0 then
      return ordered[index]
    end
  end
  return nil
end

---@class fathom.ThreadEntry
---@field author string login, without the @
---@field created_at string|nil ISO time, for a GitHub comment
---@field draft fathom.Draft|nil set for a draft of yours
---@field type string|nil the draft's type when not a note
---@field body string

---What a thread or draft says, in order: the thread's comments, then your
---drafts, labelled with `viewer` (your login, "you" when unknown).
---@param item fathom.ThreadItem
---@param viewer string|nil
---@return fathom.ThreadEntry[]
function M.item_entries(item, viewer)
  local me = string_nonempty(viewer) and viewer or "you"
  local out = {}
  for _, comment in ipairs(item.comments or {}) do
    table.insert(out, {
      author = string_nonempty(comment.author) and comment.author or "ghost",
      created_at = comment.created_at,
      body = type(comment.body) == "string" and comment.body or "",
    })
  end
  for _, draft in ipairs(item.drafts or {}) do
    table.insert(out, {
      author = me,
      draft = draft,
      type = draft.type ~= "note" and draft.type or nil,
      body = type(draft.body) == "string" and draft.body or "",
    })
  end
  return out
end

---"2 hours ago" for a comment's ISO time; "" when it has none.
---@param iso string|nil
---@param now integer
---@return string
function M.when_text(iso, now)
  local overview = require("fathom.ui.overview")
  local at = overview.iso_time(iso)
  if not at then
    return ""
  end
  return overview.ago(now - at)
end

---What a comment or draft says, on a canvas: its markdown, as the overview
---shows it. The text of a resolved thread is dimmed.
---@param canvas fathom.Canvas
---@param body string
---@param indent integer
---@param width integer
---@param dimmed boolean
function M.body_render(canvas, body, indent, width, dimmed)
  local row_first, span_first, snippet_first = #canvas.lines, #canvas.spans + 1, #canvas.snippets + 1
  require("fathom.ui.overview").markdown_render(canvas, body, indent, width)
  while #canvas.lines > row_first and vim.trim(canvas.lines[#canvas.lines]) == "" do
    table.remove(canvas.lines)
  end
  if not dimmed then
    return
  end
  for index = #canvas.spans, span_first, -1 do
    table.remove(canvas.spans, index)
  end
  for index = #canvas.snippets, snippet_first, -1 do
    table.remove(canvas.snippets, index)
  end
  for row = row_first, #canvas.lines - 1 do
    local length = #canvas.lines[row + 1]
    if length > indent then
      table.insert(canvas.spans, { row, indent, length, "FathomMuted" })
    end
  end
end

---A canvas's lines as virtual lines, each after `lead`.
---@param canvas fathom.Canvas
---@param lead { [1]: string, [2]: string }
---@param group_default string
---@return table[]
local function canvas_chunks(canvas, lead, group_default)
  local out = {}
  for _ = 1, #canvas.lines do
    table.insert(out, { lead })
  end
  local cols = {}
  -- Spans come in the order the text was written, so they never overlap.
  for _, span in ipairs(canvas.spans) do
    local row = span[1] + 1
    local text = canvas.lines[row]
    if text and span[3] > span[2] then
      local col = cols[row] or 0
      if span[2] > col then
        table.insert(out[row], { text:sub(col + 1, span[2]), group_default })
      end
      table.insert(out[row], { text:sub(span[2] + 1, span[3]), span[4] })
      cols[row] = span[3]
    end
  end
  for row, text in ipairs(canvas.lines) do
    local col = cols[row] or 0
    if col < #text or col == 0 then
      table.insert(out[row], { text:sub(col + 1), group_default })
    end
  end
  return out
end

---Virtual lines for a thread under its last line (ui.virtual_text): each
---comment's author and time, then its text, comments apart by a dashed rule.
---@param item fathom.ThreadItem
---@param width integer
---@param now integer|nil
---@param viewer string|nil
---@param draft_label string|nil what a draft says next to its author; DRAFT_LABEL_PR when nil
---@return table[] virt_lines
function M.item_virt_lines(item, width, now, viewer, draft_label)
  local frame = require("fathom.ui.frame")
  now = now or os.time()
  local sign = M.SIGNS[item.state] or M.SIGNS.open
  local bar = { "  ▎ ", sign.hl }
  local text_width = math.max(10, width - 4)
  local body_hl = item.state == "resolved" and "FathomMuted" or "Normal"
  local lines = {}
  for index, entry in ipairs(M.item_entries(item, viewer)) do
    if index > 1 then
      table.insert(lines, { bar, { string.rep("╌", math.min(text_width, 40)), "FathomFaint" } })
    end
    local head = { bar, { "@" .. entry.author, entry.draft and "FathomDraftAuthor" or "FathomAuthor" } }
    if entry.type then
      table.insert(head, { "  " .. entry.type, "FathomType" .. entry.type:sub(1, 1):upper() .. entry.type:sub(2) })
    end
    local right = entry.draft and (draft_label or M.DRAFT_LABEL_PR) or M.when_text(entry.created_at, now)
    if right ~= "" then
      table.insert(head, { "  " .. right, "FathomMuted" })
    end
    table.insert(lines, head)
    local canvas = frame.canvas_new()
    M.body_render(canvas, entry.body, 0, text_width, item.state == "resolved")
    if #canvas.lines == 0 then
      canvas.line()
    end
    vim.list_extend(lines, canvas_chunks(canvas, bar, body_hl))
  end
  return lines
end

-- Drawing -----------------------------------------------------------------------

---@class fathom.SignsState
---@field items fathom.ThreadItem[] what was drawn last
---@field viewer string|nil
---@field heights table<string, table<integer, integer>> virtual-line heights by "path\0side", by 0-based row

---@type fathom.SignsState
local drawn = { items = {}, viewer = nil, heights = {} }

---@return fathom.SignsState
function M._drawn()
  return drawn
end

---Is virtual text on (ui.virtual_text)?
---@return boolean
function M.virtual_text_enabled()
  local ui = require("fathom.config").get().ui
  return type(ui) == "table" and ui.virtual_text == true
end

---The items for a review session (a PR's or a local one) from its review
---file and, for a PR, its snapshot; with no session, the drafts of the
---review notes go to (the working tree).
---@param session table|nil
---@return fathom.ThreadItem[]
---@return string|nil viewer
function M.session_items(session)
  local drafts = require("fathom.drafts")
  local target = session and drafts.target_of(session) or drafts.target_current()
  if not target then
    return {}, nil
  end
  local review = drafts.review_load(target)
  local snapshot = drafts.session_is_pr(session) and session.snapshot or nil
  local viewer = type(snapshot) == "table" and snapshot.viewer or nil
  local opts = {
    commit = review and review.commit or nil,
    old_side_other = snapshot ~= nil and session.base_shown ~= session.base_pr,
  }
  return M.items_build(snapshot, review and review.drafts or {}, opts), viewer
end

---Whether `buf` is the file on disk at `path` in `root`, not a revision of it.
---@param buf integer
---@param root string
---@param path string
---@return boolean
local function buffer_is_file(buf, root, path)
  if vim.bo[buf].buftype ~= "" then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  return (vim.uv.fs_realpath(name) or name) == (vim.uv.fs_realpath(root .. "/" .. path) or root .. "/" .. path)
end

---An item with the buffer lines it is on. A thread on lines of a PR head
---that is not here to compare with is shown on the file.
---@param item fathom.ThreadItem
---@param buf integer
---@return fathom.ThreadItem placed a copy
function M.item_placed(item, buf)
  local placed = vim.tbl_extend("force", {}, item)
  if item.file then
    placed.at, placed.at_end = 1, 1
    return placed
  end
  local root = line_map.root_current()
  local place = root and line_map.place_of(buf, root, item.path, item.side, item.rev) or nil
  local known
  if item.kind == "draft" then
    placed.at, placed.at_end = line_map.draft_shown(buf, place, item.drafts[1])
    return placed
  end
  placed.at, placed.at_end, known = line_map.shown(buf, place, item.line, item.line_end)
  if not known then
    placed.file, placed.at, placed.at_end = true, 1, 1
  end
  return placed
end

---The items on one side of a file, each with the lines of `buf` it is on.
---GitHub names a renamed file by its new path on both sides, drafts name the
---old side by the old one, so the old side takes either.
---@param items fathom.ThreadItem[]
---@param buf integer the buffer showing that side of the file
---@param path string|nil
---@param side "LEFT"|"RIGHT"
---@param path_other string|nil the file's path on the other side
---@return fathom.ThreadItem[]
function M.items_placed(items, buf, path, side, path_other)
  local out = {}
  if not path or not vim.api.nvim_buf_is_valid(buf) then
    return out
  end
  for _, item in ipairs(items) do
    if item.side == side and (item.path == path or (side == "LEFT" and path_other and item.path == path_other)) then
      local placed = M.item_placed(item, buf)
      placed.path = path
      table.insert(out, placed)
    end
  end
  table.sort(out, item_less)
  return out
end

---Remember where the working tree's drafts are on a file's buffer, so
---sync_positions can follow edits. Outdated drafts stay where they are: they
---are on no line of this file any more, and moving one would call it fixed.
---@param buf integer
---@param placed fathom.ThreadItem[]
local function drafts_track(buf, placed)
  local root = line_map.root_current()
  local entries = {}
  for _, item in ipairs(placed) do
    local wanted = item.kind == "draft" and not item.file and item.state == "draft" and item.rev == line_map.WORKTREE
    if wanted and root and buffer_is_file(buf, root, item.path) then
      table.insert(entries, { draft = item.drafts[1], first = item.at, last = item.at_end })
    end
  end
  line_map.track(buf, entries)
end

---What a draft says next to its author in the open review.
---@return string
function M.draft_label()
  local drafts = require("fathom.drafts")
  local session = drafts.session_active()
  return drafts.session_is_pr(session) and M.DRAFT_LABEL_PR or M.DRAFT_LABEL_LOCAL
end

---Draw the items of `path` on `side` on a buffer: a sign on each item's
---first line, and with virtual text each item's comments and drafts under
---its last line.
---@param buf integer
---@param items fathom.ThreadItem[]
---@param path string|nil
---@param side "LEFT"|"RIGHT"
---@param opts { virtual_text: boolean, width: integer, viewer: string|nil, now: integer|nil, draft_label: string|nil }
---@return table<integer, integer> heights virtual lines added, by 0-based row
function M.draw(buf, items, path, side, opts)
  local heights = {}
  if not vim.api.nvim_buf_is_valid(buf) then
    return heights
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  if not path then
    return heights
  end
  local count = vim.api.nvim_buf_line_count(buf)
  for _, item in ipairs(M.items_of(items, path, side)) do
    local sign = M.SIGNS[item.state] or M.SIGNS.open
    local first, last_line = item_at(item)
    local row = math.min(first, count) - 1
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, row, 0, {
      sign_text = sign.text,
      sign_hl_group = sign.hl,
      priority = item.kind == "thread" and 20 or 30,
    })
    if opts.virtual_text then
      local last = math.min(last_line, count) - 1
      local virt_lines = M.item_virt_lines(item, opts.width, opts.now, opts.viewer, opts.draft_label)
      local ok = pcall(vim.api.nvim_buf_set_extmark, buf, ns, last, 0, { virt_lines = virt_lines })
      if ok then
        heights[last] = (heights[last] or 0) + #virt_lines
      end
    end
  end
  return heights
end

---Blank virtual lines that keep the two panes aligned where one side has
---more virtual lines under a row than the other: { side, row, count } with
---side the pane that gets them.
---@param left table<integer, integer> virtual lines by 0-based row on the old side
---@param right table<integer, integer> on the new side
---@return { side: "LEFT"|"RIGHT", row: integer, count: integer }[] sorted by row
function M.pad_plan(left, right)
  local rows = {}
  for row in pairs(left or {}) do
    rows[row] = true
  end
  for row in pairs(right or {}) do
    rows[row] = true
  end
  local out = {}
  for row in pairs(rows) do
    local diff = (left[row] or 0) - (right[row] or 0)
    if diff ~= 0 then
      table.insert(out, { side = diff > 0 and "RIGHT" or "LEFT", row = row, count = math.abs(diff) })
    end
  end
  table.sort(out, function(a, b)
    return a.row < b.row
  end)
  return out
end

---Pad the panes (see pad_plan); the padding drawn before is cleared first.
---@param orig_buf integer|nil
---@param mod_buf integer|nil
---@param left table<integer, integer>
---@param right table<integer, integer>
function M.pad(orig_buf, mod_buf, left, right)
  for _, buf in ipairs({ orig_buf or -1, mod_buf or -1 }) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns_padding, 0, -1)
    end
  end
  if not (orig_buf and mod_buf and vim.api.nvim_buf_is_valid(orig_buf) and vim.api.nvim_buf_is_valid(mod_buf)) then
    return
  end
  for _, pad in ipairs(M.pad_plan(left, right)) do
    local buf = pad.side == "LEFT" and orig_buf or mod_buf
    local blank = {}
    for _ = 1, pad.count do
      table.insert(blank, { { "", "Normal" } })
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, ns_padding, pad.row, 0, { virt_lines = blank })
  end
end

---Virtual-line heights the last draw added on `path`'s `side`, by 0-based
---row.
---@param path string|nil
---@param side "LEFT"|"RIGHT"
---@return table<integer, integer>
function M.virt_heights(path, side)
  if not path then
    return {}
  end
  return drawn.heights[path .. "\0" .. side] or {}
end

---@param buf integer|nil
---@return integer
local function width_for(buf)
  for _, win in ipairs(buf and vim.fn.win_findbuf(buf) or {}) do
    return math.max(20, math.min(M.VIRT_WIDTH_MAX, vim.api.nvim_win_get_width(win) - 8))
  end
  return M.VIRT_WIDTH_MAX
end

---Draw the current review's drafts on an ordinary file buffer (notes outside
---a diff), on the new side, and track them (see sync_positions).
---@param buf integer|nil
function M.render_plain_buffer(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local file = require("fathom.diff_tab").file_plain(buf)
  if not file then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    line_map.track(buf, {})
    return
  end
  local ok, items = pcall(M.session_items, require("fathom.drafts").session_active())
  if not ok then
    items = {}
  end
  require("fathom.ui.frame").highlights_setup()
  local placed = M.items_placed(items, buf, file, "RIGHT")
  M.draw(buf, placed, file, "RIGHT", {
    virtual_text = M.virtual_text_enabled(),
    width = width_for(buf),
    now = os.time(),
    draft_label = M.draft_label(),
  })
  drafts_track(buf, placed)
end

---Edits move the tracking marks; once the file is written, store the lines
---the drafts ended up on, so notes keep pointing at the same code after lines
---are added or removed above them. Only a working-tree review moves
---(drafts.drafts_relocate).
---@param buf integer
---@return integer moved
function M.sync_positions(buf)
  local lines_by_id = line_map.tracks_read(buf)
  if next(lines_by_id) == nil then
    return 0
  end
  local drafts = require("fathom.drafts")
  local review = drafts.review_current()
  if not review then
    return 0
  end
  local moves = {}
  for id, lines in pairs(lines_by_id) do
    local draft = require("fathom.core.review").review_draft_find(review, id)
    local anchor = draft and draft.anchor
    if anchor and anchor.line and (lines.line ~= anchor.line or lines.line_end ~= anchor.line_end) then
      moves[id] = lines
    end
  end
  local moved, err = drafts.drafts_relocate(moves)
  if err then
    vim.notify("Could not move the drafts with the edit: " .. err, vim.log.levels.WARN, { title = "fathom.nvim" })
  end
  if moved > 0 then
    M.render_plain_buffer(buf)
    M.refresh()
  end
  return moved
end

---Draw again on the review's two panes, and on the ordinary file buffers
---shown in the current tab, from the review file and (for a PR) the
---snapshot. Pads the panes so their virtual lines stay aligned.
function M.refresh()
  local drafts = require("fathom.drafts")
  local diff_tab = require("fathom.diff_tab")
  local session = drafts.session_active()
  local orig_buf, mod_buf = diff_tab.buffers()
  require("fathom.ui.frame").highlights_setup()
  local ok, items, viewer = pcall(M.session_items, session)
  if not ok then
    items, viewer = {}, nil
  end
  drawn = { items = items, viewer = viewer, heights = {} }
  local orig_path, mod_path = diff_tab.paths()
  local virtual_text = M.virtual_text_enabled()
  local now = os.time()
  local label = M.draft_label()
  local heights_by_side = { LEFT = {}, RIGHT = {} }
  for _, pane in ipairs({ { orig_buf, orig_path, "LEFT", mod_path }, { mod_buf, mod_path, "RIGHT", orig_path } }) do
    local buf, path, side = pane[1], pane[2], pane[3]
    if buf and vim.api.nvim_buf_is_valid(buf) then
      local placed = M.items_placed(items, buf, path, side, pane[4])
      if side == "RIGHT" then
        drafts_track(buf, placed)
      end
      local heights = M.draw(buf, placed, path, side, {
        virtual_text = virtual_text,
        width = width_for(buf),
        viewer = viewer,
        now = now,
        draft_label = label,
      })
      heights_by_side[side] = heights
      if path then
        drawn.heights[path .. "\0" .. side] = heights
      end
    end
  end
  M.pad(orig_buf, mod_buf, heights_by_side.LEFT, heights_by_side.RIGHT)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if buf ~= orig_buf and buf ~= mod_buf and diff_tab.file_plain(buf) then
      M.render_plain_buffer(buf)
    end
  end
end

---Clear every buffer of what was drawn.
function M.clear_all()
  line_map.clear()
  drawn = { items = {}, viewer = nil, heights = {} }
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      vim.api.nvim_buf_clear_namespace(buf, ns_padding, 0, -1)
    end
  end
end

-- Navigation --------------------------------------------------------------------

---@param msg string
local function notify(msg)
  vim.notify(msg, vim.log.levels.INFO, { title = "fathom.nvim" })
end

---Paths in file-panel order, nil without a file panel.
---@param tab integer
---@return string[]|nil
function M.file_order(tab)
  local explorer = require("fathom.diff_tab").explorer(tab)
  if not explorer or not explorer.tree then
    return nil
  end
  local ok, tree = pcall(require, "codediff.ui.explorer.tree")
  if not ok then
    return nil
  end
  local listed_ok, nodes = pcall(tree.get_all_files, explorer.tree)
  if not listed_ok then
    return nil
  end
  local order = {}
  for _, node in ipairs(nodes or {}) do
    if node.data and type(node.data.path) == "string" then
      table.insert(order, node.data.path)
    end
  end
  return order
end

---The old path to the new one of the files the panel lists as renamed, so
---the old side's drafts are walked with their file.
---@param tab integer
---@return table<string, string>
local function renames(tab)
  local explorer = require("fathom.diff_tab").explorer(tab)
  local tree_ok, tree = pcall(require, "codediff.ui.explorer.tree")
  local listed_ok, nodes = pcall(function()
    return tree_ok and explorer and explorer.tree and tree.get_all_files(explorer.tree) or {}
  end)
  local out = {}
  for _, node in ipairs(listed_ok and nodes or {}) do
    local data = node.data
    if data and type(data.old_path) == "string" and data.old_path ~= "" and data.old_path ~= data.path then
      out[data.old_path] = data.path
    end
  end
  return out
end

---Where the cursor is in the review: path, side, line.
---@return { path: string|nil, side: "LEFT"|"RIGHT", line: integer }
function M.cursor_position()
  local file, line, side = require("fathom.diff_tab").cursor_position()
  return { path = file, side = side == "old" and "LEFT" or "RIGHT", line = line or 1 }
end

---The threads and drafts on the cursor's line, threads first.
---@param session table
---@return fathom.ThreadItem[]
function M.items_under_cursor(session)
  local position = M.cursor_position()
  if not position.path then
    return {}
  end
  local path_old, path_new = require("fathom.diff_tab").paths()
  local path_other = position.path == path_old and path_new or nil
  local buf = vim.api.nvim_get_current_buf()
  local placed = M.items_placed(M.session_items(session), buf, position.path, position.side, path_other)
  return M.items_at(placed, position.path, position.side, position.line)
end

---How often item_show looks whether codediff has drawn the file.
M.SHOW_POLL_MS = 5
---@type integer the item_show running last; an earlier one gives way
local show_last = 0

---Put the cursor on an item in the diff, opening its file through the file
---panel when another file shows. `on_done(ok)` once the cursor is there.
---@param session FathomPrSession
---@param item fathom.ThreadItem
---@param on_done fun(ok: boolean)|nil
function M.item_show(session, item, on_done)
  on_done = on_done or function() end
  show_last = show_last + 1
  local show = show_last
  local diff_tab = require("fathom.diff_tab")
  local tab = session.tab
  if not vim.api.nvim_tabpage_is_valid(tab) then
    on_done(false)
    return
  end
  local function land()
    local ok, lifecycle = pcall(require, "codediff.ui.lifecycle")
    if not ok then
      on_done(false)
      return
    end
    local original_win, modified_win = lifecycle.get_windows(tab)
    local win = item.side == "LEFT" and original_win or modified_win
    if not (win and vim.api.nvim_win_is_valid(win)) then
      on_done(false)
      return
    end
    vim.api.nvim_set_current_win(win)
    local line = M.item_placed(item, vim.api.nvim_win_get_buf(win)).at
    pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
    on_done(true)
  end
  local orig_path, mod_path = diff_tab.paths()
  if orig_path == item.path or mod_path == item.path then
    land()
    return
  end
  local explorer = diff_tab.explorer(tab)
  local tree_ok, tree = pcall(require, "codediff.ui.explorer.tree")
  local file_data = nil
  for _, node in ipairs(explorer and tree_ok and tree.get_all_files(explorer.tree) or {}) do
    if node.data.path == item.path then
      file_data = node.data
      break
    end
  end
  if not file_data then
    notify("Not in this review's file list: " .. item.path)
    on_done(false)
    return
  end
  explorer.on_file_select(file_data)
  -- codediff names the new file first, then swaps its buffers in and puts the
  -- cursor on the first change once the diff is computed; the item's line
  -- comes after that. A file shown on one side only has no diff to wait for.
  local deadline = vim.uv.now() + 5000
  local undrawn_until = vim.uv.now() + 1000
  local function poll()
    -- Another jump, or a float opened meanwhile, has the cursor now.
    if show ~= show_last or vim.api.nvim_win_get_config(0).relative ~= "" then
      on_done(false)
      return
    end
    local orig, mod = diff_tab.paths()
    local diff = diff_tab.session(tab)
    local drawn = diff ~= nil and diff.stored_diff_result ~= nil or vim.uv.now() > undrawn_until
    if drawn and (orig == item.path or mod == item.path) then
      land()
      return
    end
    if vim.uv.now() > deadline then
      on_done(false)
      return
    end
    vim.defer_fn(poll, M.SHOW_POLL_MS)
  end
  vim.defer_fn(poll, M.SHOW_POLL_MS)
end

---]n / [n in a review: the next or previous draft or thread, across
---files in file-panel order. From an item (`current_key`, the thread
---float's) its neighbour; else from the cursor. `on_done(item)` once the
---cursor is on it.
---@param delta integer
---@param current_key string|nil
---@param on_done fun(item: fathom.ThreadItem)|nil
---@return boolean moved
function M.jump(delta, current_key, on_done)
  local session = require("fathom.drafts").session_active()
  if not session then
    return false
  end
  local items = M.session_items(session)
  local file_order = M.file_order(session.tab)
  if not file_order then
    local position = M.cursor_position()
    file_order = position.path and { position.path } or nil
  end
  local diff_tab = require("fathom.diff_tab")
  local buf_old, buf_new = diff_tab.buffers()
  local path_old, path_new = diff_tab.paths()
  -- The file on screen by the lines its items are on there.
  local placed_by_key = {}
  for _, pane in ipairs({ { buf_old, path_old, "LEFT", path_new }, { buf_new, path_new, "RIGHT" } }) do
    for _, placed in ipairs(pane[1] and M.items_placed(items, pane[1], pane[2], pane[3], pane[4]) or {}) do
      placed_by_key[placed.key] = placed
    end
  end
  local renamed = renames(session.tab)
  items = vim.tbl_map(function(item)
    item = placed_by_key[item.key] or item
    if item.side == "LEFT" and renamed[item.path] then
      return vim.tbl_extend("force", {}, item, { path = renamed[item.path] })
    end
    return item
  end, items)
  local position = M.cursor_position()
  if position.side == "LEFT" and position.path then
    position.path = renamed[position.path] or position.path
  end
  local ordered = M.nav_order(items, file_order)
  local target = M.nav_target(ordered, file_order, position, delta, current_key)
  if not target then
    notify(delta > 0 and "No more comments or threads" or "No previous comments or threads")
    return false
  end
  M.item_show(session, target, function(ok)
    if ok and on_done then
      on_done(target)
    end
  end)
  return true
end

return M
