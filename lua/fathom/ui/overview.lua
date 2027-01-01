-- The PR overview (<leader>vo, :Fathom overview): a large box over the diff
-- with a pinned header (what the PR is and where it stands) and a scrolling
-- conversation (the description, then comments, reviews and pushes, oldest
-- first), drawn from the cache snapshot on the session.
--
-- The render functions (render_*) are plain data in, canvas out, and tested
-- directly. Nothing here waits on the network: R starts a pull in the
-- background (pr.refresh), and a PR comment shows at once with "posting" and
-- settles when GitHub answers.
local M = {}

local frame = require("fathom.ui.frame")
local github = require("fathom.github")
local markdown_table = require("fathom.ui.markdown_table")

M.WIDTH = 130
M.TEXT_WIDTH = 96
M.TICK_MS = 100

local PAD = 2
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "fathom.nvim" })
end

-- Time ----------------------------------------------------------------------------

---Seconds since the epoch for an ISO 8601 UTC time ("2026-12-10T09:30:00Z");
---nil for anything else.
---@param text any
---@return integer|nil
function M.iso_time(text)
  if type(text) ~= "string" then
    return nil
  end
  local year, month, day, hour, min, sec = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
  if not year then
    return nil
  end
  local fields = { year = tonumber(year), month = tonumber(month), day = tonumber(day), hour = tonumber(hour), min = tonumber(min), sec = tonumber(sec) }
  if fields.month < 1 or fields.month > 12 or fields.day < 1 or fields.day > 31 or fields.hour > 23 or fields.min > 59 or fields.sec > 60 then
    return nil
  end
  -- os.time reads the table as local time; days since the epoch keep it UTC.
  local y, m = fields.year, fields.month
  if m <= 2 then
    y, m = y - 1, m + 12
  end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400) + math.floor((153 * (m - 3) + 2) / 5) + fields.day - 719469
  return days * 86400 + fields.hour * 3600 + fields.min * 60 + fields.sec
end

---"just now", "4 min ago", "3 hours ago", "2 days ago".
---@param seconds integer|nil
---@return string
function M.ago(seconds)
  if type(seconds) ~= "number" or seconds < 60 then
    return "just now"
  end
  local function plural(n, unit)
    return string.format("%d %s%s ago", n, unit, n == 1 and "" or "s")
  end
  if seconds < 3600 then
    return math.floor(seconds / 60) .. " min ago"
  end
  if seconds < 86400 then
    return plural(math.floor(seconds / 3600), "hour")
  end
  if seconds < 86400 * 60 then
    return plural(math.floor(seconds / 86400), "day")
  end
  if seconds < 86400 * 730 then
    return plural(math.floor(seconds / (86400 * 30)), "month")
  end
  return plural(math.floor(seconds / (86400 * 365)), "year")
end

---How long ago an ISO time was; "" when it is not one.
---@param iso any
---@param now integer
---@return string
local function ago_of(iso, now)
  local at = M.iso_time(iso)
  if not at then
    return ""
  end
  return M.ago(now - at)
end

-- The view ------------------------------------------------------------------------

---@class fathom.OverviewPost
---@field body string
---@field status "posting"|"failed"|"posted"
---@field error string|nil why GitHub did not take it
---@field comment fathom.PostedComment|nil what GitHub made of it
---@field created integer when it was written (os.time)
---@field key string|nil its name in the file of comments not posted yet

---@class fathom.OverviewView
---@field number integer
---@field title string|nil the session's title, until a snapshot has one
---@field commit string|nil the review's commit
---@field snapshot fathom.Cache|nil
---@field refreshing boolean
---@field refresh_error string|nil
---@field refreshed_at integer|nil
---@field posts fathom.OverviewPost[]
---@field now integer

---The view of a PR session as the overview draws it.
---@param session FathomPrSession
---@param now integer|nil
---@return fathom.OverviewView
function M.view_of(session, now)
  return {
    number = session.number,
    title = session.title,
    commit = session.pr_oid,
    snapshot = session.snapshot,
    refreshing = session.refresh_running == true,
    refresh_error = session.refresh_error,
    refreshed_at = session.refreshed_at,
    posts = session.comment_posts or {},
    now = now or os.time(),
  }
end

-- Canvas helpers -------------------------------------------------------------------

---@param chunks ({ [1]: string, [2]: string|nil })[]
---@return integer
local function chunks_width(chunks)
  local used = 0
  for _, chunk in ipairs(chunks) do
    used = used + frame.text_width(chunk[1])
  end
  return used
end

---Cut the widest chunks until `chunks` is `over` cells narrower.
---@param chunks ({ [1]: string, [2]: string|nil })[]
---@param over integer
---@return integer over what is still too wide
local function chunks_cut(chunks, over)
  while over > 0 do
    local widest, widest_width = nil, 1
    for index, chunk in ipairs(chunks) do
      local width = frame.text_width(chunk[1])
      if width > widest_width and vim.trim(chunk[1]) ~= "" then
        widest, widest_width = index, width
      end
    end
    if not widest then
      return over
    end
    local keep = math.max(1, widest_width - over)
    local chunk = chunks[widest]
    chunks[widest] = { frame.text_truncate(chunk[1], keep), chunk[2] }
    over = over - (widest_width - frame.text_width(chunks[widest][1]))
  end
  return over
end

---A line with `left` chunks and `right` chunks pushed to `width` (minus
---PAD). When both do not fit, the right side's widest chunks are cut, then
---the left side's.
---@param canvas fathom.Canvas
---@param width integer
---@param left ({ [1]: string, [2]: string|nil })[]
---@param right ({ [1]: string, [2]: string|nil })[]
---@return integer row
local function line_split(canvas, width, left, right)
  local room = width - PAD
  local over = chunks_width(left) + chunks_width(right) + 1 - room
  if over > 0 then
    -- The right side gives way first, down to a third of the line.
    local right_over = math.min(over, math.max(0, chunks_width(right) - math.floor(room / 3)))
    over = over - right_over + chunks_cut(right, right_over)
  end
  if over > 0 then
    over = chunks_cut(left, over)
  end
  if over > 0 then
    chunks_cut(right, over)
  end
  local chunks = vim.list_extend({}, left)
  table.insert(chunks, { frame.spaces(room - chunks_width(left) - chunks_width(right)), nil })
  vim.list_extend(chunks, right)
  return canvas.line(chunks)
end

---@param frame_count integer
---@return string
local function spinner(frame_count)
  return SPINNER[(frame_count or 0) % #SPINNER + 1]
end

---One line: whitespace runs, newlines included, become one space.
---@param text string
---@return string
local function one_line(text)
  return vim.trim((tostring(text or ""):gsub("%s+", " ")))
end

-- Markdown --------------------------------------------------------------------------

---A heading's text without the #s that may close it. In steps, each in one
---pass: other people write these lines, and one pattern for all of it takes
---minutes on a long run of spaces.
---@param text string
---@return string
local function heading_trim(text)
  text = vim.trim(text)
  local closing = text:reverse():match("^#+")
  if not closing then
    return text
  end
  local rest = text:sub(1, #text - #closing)
  if rest == "" then
    return ""
  end
  return rest:sub(-1) == " " and vim.trim(rest) or text
end

---Append markdown to a canvas, lightly: headings lose their #s and turn
---bold, bullets become dots, fenced code is indented behind a bar and never
---wrapped, quotes get a bar, tables get aligned columns
---(ui.markdown_table); paragraphs are joined and wrapped at `width`.
---Text rows are handed to the markdown_inline treesitter parser (inline
---code, emphasis) through the canvas's snippets.
---@param canvas fathom.Canvas
---@param text string
---@param indent integer columns before the text
---@param width integer columns for the text
---@param table_width integer|nil columns for a table; `width` when nil
function M.markdown_render(canvas, text, indent, width, table_width)
  local lead = frame.spaces(indent)
  local inline = { rows = {}, code = {}, lang = "markdown_inline" }
  local emitted, last_blank = false, false

  local function text_row(prefix, prefix_group, body)
    local row = canvas.line({ { lead, nil }, { prefix, prefix_group }, { body, nil } })
    local col = #lead + #prefix
    table.insert(inline.rows, { row = row, col = col, limit = col + #body })
    table.insert(inline.code, body)
    emitted, last_blank = true, false
  end

  local function blank()
    if emitted and not last_blank then
      canvas.line()
      last_blank = true
    end
  end

  local paragraph = {}
  local function flush()
    if #paragraph == 0 then
      return
    end
    for _, wrapped in ipairs(frame.text_wrap(table.concat(paragraph, " "), width)) do
      text_row("", nil, wrapped)
    end
    paragraph = {}
  end

  local function item(marker, body, depth)
    local prefix = frame.spaces(depth * 2) .. marker
    local hang = frame.spaces(frame.text_width(prefix))
    local wrapped = frame.text_wrap(body, math.max(10, width - frame.text_width(prefix)))
    if #wrapped == 0 then
      wrapped = { "" }
    end
    for index, piece in ipairs(wrapped) do
      if index == 1 then
        text_row(prefix, "FathomFaint", piece)
      else
        text_row(hang, nil, piece)
      end
    end
  end

  ---@type string|nil the backticks or tildes that opened the fence we are in
  local fence_open = nil
  local table_last = 0 -- the last line of the table drawn last
  local source = (text or ""):gsub("\r\n", "\n"):gsub("%z", ""):gsub("\t", "  ")
  local lines = vim.split(source, "\n", { plain = true })
  for index, line in ipairs(lines) do
    local level, heading = line:match("^%s*(#+)%s+(.*)$")
    local bullet_space, bullet = line:match("^(%s*)[-*+]%s+(.*)$")
    local number_space, number, numbered = line:match("^(%s*)(%d+)[.)]%s+(.*)$")
    local quote = line:match("^%s*>%s?(.*)$")
    local fence, fence_info = line:match("^%s*(```+)(.*)$")
    if not fence then
      fence, fence_info = line:match("^%s*(~~~+)(.*)$")
    elseif fence_info:find("`", 1, true) then
      fence = nil -- code in a line, not a fence
    end
    if index <= table_last then
      -- Drawn with its table.
    elseif fence and not fence_open then
      flush()
      fence_open = fence
    elseif fence and fence:sub(1, 1) == fence_open:sub(1, 1) and #fence >= #fence_open and vim.trim(fence_info) == "" then
      fence_open = nil
    elseif fence_open then
      canvas.line({ { lead, nil }, { "▎ ", "FathomFaint" }, { frame.text_truncate(line, width - 2), "FathomCode" } })
      emitted, last_blank = true, false
    elseif vim.trim(line) == "" then
      flush()
      blank()
    elseif heading and #level <= 6 then
      flush()
      blank()
      heading = heading_trim(heading)
      canvas.line({ { lead, nil }, { frame.text_truncate(heading, width), level == "#" and "FathomTitle" or "FathomHeading" } })
      emitted, last_blank = true, false
    elseif bullet then
      flush()
      item("• ", bullet, math.min(3, math.floor(#bullet_space / 2)))
    elseif numbered then
      flush()
      item(number .. ". ", numbered, math.min(3, math.floor(#number_space / 2)))
    elseif quote then
      flush()
      for _, wrapped in ipairs(frame.text_wrap(quote, width - 2)) do
        text_row("│ ", "FathomFaint", wrapped)
      end
    else
      local parsed = markdown_table.parse(lines, index)
      if parsed then
        flush()
        blank()
        markdown_table.render(canvas, parsed, indent, table_width or width, inline)
        table_last = parsed.last
        emitted, last_blank = true, false
      else
        table.insert(paragraph, vim.trim(line))
      end
    end
  end
  flush()
  if #inline.rows > 0 then
    table.insert(canvas.snippets, inline)
  end
end

-- Header ---------------------------------------------------------------------------

local STATE_PILL = {
  OPEN = { "open", "FathomStateOpen" },
  CLOSED = { "closed", "FathomStateClosed" },
  MERGED = { "merged", "FathomStateMerged" },
}

---Each reviewer's standing: their latest approve or request for changes (a
---dismissed review clears it), in the order they last stood.
---@param reviews table[]
---@return { author: string, state: "APPROVED"|"CHANGES_REQUESTED" }[]
function M.review_standing(reviews)
  local latest, order = {}, {}
  for _, review in ipairs(reviews or {}) do
    local author = type(review) == "table" and review.author or nil
    if type(author) == "string" and author ~= "" then
      if review.state == "APPROVED" or review.state == "CHANGES_REQUESTED" then
        if not latest[author] then
          table.insert(order, author)
        end
        latest[author] = review.state
      elseif review.state == "DISMISSED" then
        latest[author] = nil
      end
    end
  end
  local out = {}
  for _, author in ipairs(order) do
    if latest[author] then
      table.insert(out, { author = author, state = latest[author] })
    end
  end
  return out
end

---What the freshness corner says.
---@param view fathom.OverviewView
---@param frame_count integer
---@return ({ [1]: string, [2]: string|nil })[]
function M.freshness_chunks(view, frame_count)
  local snapshot = view.snapshot
  local cached = snapshot and type(snapshot.fetched_at) == "number"
      and ("cached " .. M.ago(view.now - snapshot.fetched_at))
    or "not read from GitHub yet"
  if view.refreshing then
    return { { spinner(frame_count) .. " ", "FathomBusy" }, { cached, "FathomMuted" } }
  end
  if view.refresh_error then
    return { { cached .. "  ", "FathomMuted" }, { "✗ " .. one_line(view.refresh_error), "FathomError" } }
  end
  if view.refreshed_at then
    local since = view.now - view.refreshed_at
    return { { since < 60 and "updated just now" or ("updated " .. M.ago(since)), "FathomMuted" } }
  end
  return { { cached, "FathomMuted" } }
end

---The header: number, title and state; author, branches, commit and
---diffstat; checks, reviews, open threads and freshness.
---@param view fathom.OverviewView
---@param width integer
---@param frame_count integer|nil
---@return fathom.Canvas
function M.render_header(view, width, frame_count)
  local canvas = frame.canvas_new()
  local pad = { frame.spaces(PAD), nil }
  local snapshot = view.snapshot or {}

  local title = snapshot.title and snapshot.title ~= "" and snapshot.title or view.title or ""
  local pill = STATE_PILL[snapshot.state]
  local right = pill and { { " " .. pill[1] .. " ", pill[2] } } or {}
  line_split(canvas, width, { pad, { "#" .. view.number, "FathomMuted" }, { " ", nil }, { title, "FathomTitle" } }, right)

  local commit = (view.commit and view.commit ~= "" and view.commit or snapshot.head_oid or ""):sub(1, 7)
  local left = { pad }
  if snapshot.author and snapshot.author ~= "" then
    vim.list_extend(left, { { "@" .. snapshot.author, "FathomAuthor" }, { "  ", nil } })
  end
  if snapshot.base and snapshot.base ~= "" then
    vim.list_extend(left, { { snapshot.base, "FathomMuted" }, { " ← ", "FathomFaint" }, { snapshot.head or "", "FathomMuted" }, { "  ", nil } })
  end
  table.insert(left, { commit, "FathomHash" })
  right = {}
  if view.snapshot then
    local files = tonumber(snapshot.changed_files) or #(snapshot.files or {})
    right = {
      { "+" .. (tonumber(snapshot.additions) or 0), "FathomAdd" },
      { " ", nil },
      { "−" .. (tonumber(snapshot.deletions) or 0), "FathomDel" },
      { "  " .. files .. (files == 1 and " file" or " files"), "FathomMuted" },
    }
  end
  line_split(canvas, width, left, right)

  left = { pad }
  local counts = { passed = 0, failed = 0, pending = 0 }
  for _, check in ipairs(snapshot.checks or {}) do
    if type(check) == "table" and counts[check.state] then
      counts[check.state] = counts[check.state] + 1
    end
  end
  local function gap()
    if #left > 1 then
      table.insert(left, { "   ", nil })
    end
  end
  if counts.passed + counts.failed + counts.pending == 0 then
    table.insert(left, { "no checks", "FathomFaint" })
  else
    if counts.passed > 0 then
      vim.list_extend(left, { { "✓ ", "FathomOk" }, { counts.passed .. " passed", nil } })
    end
    if counts.failed > 0 then
      gap()
      vim.list_extend(left, { { "✗ ", "FathomError" }, { counts.failed .. " failed", nil } })
    end
    if counts.pending > 0 then
      gap()
      vim.list_extend(left, { { "● ", "FathomBusy" }, { counts.pending .. " running", nil } })
    end
  end
  for _, standing in ipairs(M.review_standing(snapshot.reviews)) do
    gap()
    table.insert(left, { "@" .. standing.author, "FathomAuthor" })
    if standing.state == "APPROVED" then
      table.insert(left, { " approved", "FathomStateApproved" })
    else
      table.insert(left, { " requested changes", "FathomStateChanges" })
    end
  end
  local threads = snapshot.threads or {}
  if #threads > 0 then
    local open = 0
    for _, thread in ipairs(threads) do
      if not thread.resolved then
        open = open + 1
      end
    end
    gap()
    table.insert(left, { string.format("%d of %d thread%s open", open, #threads, #threads == 1 and "" or "s"), "FathomMuted" })
  end
  line_split(canvas, width, left, M.freshness_chunks(view, frame_count or 0))
  return canvas
end

-- Body -------------------------------------------------------------------------------

local REVIEW_VERB = {
  APPROVED = { "approved", "FathomStateApproved" },
  CHANGES_REQUESTED = { "requested changes", "FathomStateChanges" },
  COMMENTED = { "reviewed", "FathomMuted" },
  DISMISSED = { "reviewed (dismissed)", "FathomMuted" },
}

---How many threads a review started, by the review of each thread's first
---comment.
---@param snapshot table
---@param review_id string
---@return integer
local function review_thread_count(snapshot, review_id)
  local count = 0
  for _, thread in ipairs(snapshot.threads or {}) do
    local first = type(thread.comments) == "table" and thread.comments[1] or nil
    if first and first.review_id == review_id then
      count = count + 1
    end
  end
  return count
end

---The entries the body lists after the description: the snapshot's timeline,
---then the comments posted here that it does not have yet.
---@param view fathom.OverviewView
---@return table[]
function M.entries(view)
  local snapshot = view.snapshot or {}
  local out = {}
  local known = {}
  for _, entry in ipairs(snapshot.timeline or {}) do
    if type(entry) == "table" then
      table.insert(out, entry)
      if entry.id then
        known[entry.id] = true
      end
    end
  end
  for _, post in ipairs(view.posts or {}) do
    if not (post.comment and known[post.comment.id]) then
      table.insert(out, { kind = "post", post = post })
    end
  end
  return out
end

---The body: the description as the first entry, then the conversation, then
---a line saying how to write a comment.
---@param view fathom.OverviewView
---@param width integer
---@param frame_count integer|nil
---@return fathom.Canvas canvas with `items`, the 0-based row of each entry's first line
function M.render_body(view, width, frame_count)
  local canvas = frame.canvas_new()
  ---@diagnostic disable-next-line: inject-field
  canvas.items = {}
  local snapshot = view.snapshot or {}
  local text_width = math.max(20, math.min(width - PAD * 2, M.TEXT_WIDTH))
  local table_width = math.max(text_width, width - PAD * 2)
  local box = PAD * 2 + text_width
  local indent = { frame.spaces(PAD), nil }
  local viewer = snapshot.viewer and snapshot.viewer ~= "" and snapshot.viewer or "you"

  local function rule()
    canvas.line({ { frame.spaces(PAD) .. string.rep("─", text_width), "FathomRule" } })
  end

  local author = snapshot.author and snapshot.author ~= "" and snapshot.author or nil
  table.insert(canvas.items, line_split(canvas, box,
    { indent, { author and ("@" .. author) or "The description", author and "FathomAuthor" or "FathomMuted" }, { "  opened", "FathomMuted" } },
    { { ago_of(snapshot.created_at, view.now), "FathomMuted" } }))
  canvas.line()
  if not view.snapshot then
    canvas.line({ indent, { "Not read from GitHub yet; R reads it.", "FathomFaint" } })
  elseif vim.trim(snapshot.body or "") == "" then
    canvas.line({ indent, { "No description.", "FathomFaint" } })
  else
    M.markdown_render(canvas, snapshot.body, PAD, text_width, table_width)
  end

  for _, entry in ipairs(M.entries(view)) do
    canvas.line()
    rule()
    local left = { indent }
    local right = { { ago_of(entry.created_at, view.now), "FathomMuted" } }
    local body = entry.body
    if entry.kind == "post" then
      local post = entry.post
      body = post.body
      vim.list_extend(left, { { "@" .. viewer, "FathomAuthor" }, { "  commented", "FathomMuted" } })
      if post.status == "posting" then
        right = { { spinner(frame_count or 0) .. " ", "FathomBusy" }, { "posting", "FathomMuted" } }
      elseif post.status == "failed" then
        right = { { "✗ not posted: " .. one_line(post.error or "GitHub did not take it") .. ", c to retry", "FathomError" } }
        -- The reason must not crowd out the key: cut the reason, keep ", c to retry".
        local room = box - PAD - chunks_width(left) - 1
        if frame.text_width(right[1][1]) > room then
          local reason = frame.text_truncate(one_line(post.error or ""), math.max(1, room - frame.text_width("✗ not posted: , c to retry")))
          right = { { "✗ not posted: " .. reason .. ", c to retry", "FathomError" } }
        end
      else
        local at = post.comment and M.iso_time(post.comment.created_at) or post.created
        right = { { M.ago(view.now - (at or view.now)), "FathomMuted" } }
      end
    elseif entry.kind == "review" then
      local verb = REVIEW_VERB[entry.state] or { "reviewed", "FathomMuted" }
      vim.list_extend(left, { { "@" .. (entry.author or "?"), "FathomAuthor" }, { "  ", nil }, verb })
      local threads = entry.id and review_thread_count(snapshot, entry.id) or 0
      if threads > 0 then
        table.insert(left, { string.format("  %d inline thread%s", threads, threads == 1 and "" or "s"), "FathomMuted" })
      end
    elseif entry.kind == "push" then
      local commits = type(entry.commits) == "table" and entry.commits or {}
      local who = entry.author and entry.author ~= "" and ("@" .. entry.author) or "Someone"
      vim.list_extend(left, {
        { who, "FathomAuthor" },
        { string.format("  pushed %d commit%s", #commits, #commits == 1 and "" or "s"), "FathomMuted" },
      })
    else
      vim.list_extend(left, { { "@" .. (entry.author or "?"), "FathomAuthor" }, { "  commented", "FathomMuted" } })
    end
    table.insert(canvas.items, line_split(canvas, box, left, right))

    if entry.kind == "push" then
      canvas.line()
      for _, commit in ipairs(entry.commits or {}) do
        local hash = tostring(commit.oid or ""):sub(1, 7)
        canvas.line({ indent, { hash, "FathomHash" }, { "  " .. frame.text_truncate(commit.headline or "", text_width - #hash - 2), nil } })
      end
    elseif type(body) == "string" and vim.trim(body) ~= "" then
      canvas.line()
      M.markdown_render(canvas, body, PAD, text_width, table_width)
    end
  end

  canvas.line()
  rule()
  canvas.line({ indent, { "c", "FathomKey" }, { " write a comment on the PR", "FathomMuted" } })
  return canvas
end

-- Comments not posted yet ---------------------------------------------------------------

-- Written to a file beside the review before gh is asked, and taken out once
-- GitHub has them, so neither a failure after the review closed nor quitting
-- Neovim loses one.
M.POSTS_VERSION = 1
M.POST_UNKNOWN = "Neovim closed before GitHub answered; look for it here first"

---@param session FathomPrSession
---@return string|nil
local function posts_path(session)
  local slug = type(session.repo) == "table" and session.repo.slug or nil
  if not slug or not session.number then
    return nil
  end
  local path = require("fathom.core.storage").review_pr_path(slug, session.number)
  return path and (path:gsub("%.json$", ".comments.json")) or nil
end

---Change one entry of the file: `entry` nil takes it out.
---@param session FathomPrSession
---@param key string
---@param entry { body: string, created: integer, error: string|nil }|nil
---@return string|nil err
local function posts_file_set(session, key, entry)
  local path = posts_path(session)
  if not path then
    return nil
  end
  local storage = require("fathom.core.storage")
  local data, read_err = storage.json_read(path, M.POSTS_VERSION)
  if read_err then
    return read_err
  end
  local posts = data and type(data.posts) == "table" and data.posts or {}
  posts[key] = entry
  if next(posts) == nil then
    local _, delete_err = storage.file_delete(path)
    return delete_err
  end
  local _, write_err = storage.json_write(path, { posts = posts }, M.POSTS_VERSION)
  return write_err
end

---Bring the comments an earlier session could not post into this one, as
---failed. Once per session.
---@param session FathomPrSession
local function posts_load(session)
  if session.comment_posts_loaded then
    return
  end
  session.comment_posts_loaded = true
  local path = posts_path(session)
  local data = path and require("fathom.core.storage").json_read(path, M.POSTS_VERSION) or nil
  local posts = {}
  for key, entry in pairs(data and type(data.posts) == "table" and data.posts or {}) do
    if type(entry) == "table" and type(entry.body) == "string" then
      table.insert(posts, {
        key = key,
        body = entry.body,
        status = "failed",
        error = entry.error or M.POST_UNKNOWN,
        created = type(entry.created) == "number" and entry.created or os.time(),
      })
    end
  end
  table.sort(posts, function(a, b)
    return a.created < b.created
  end)
  session.comment_posts = vim.list_extend(posts, session.comment_posts or {})
end

---A failed comment that GitHub took after all (gh timed out, say) shows up in
---the timeline a later pull reads: that one is posted, not to be sent again.
---@param session FathomPrSession
local function posts_reconcile(session)
  local snapshot = session.snapshot
  if type(snapshot) ~= "table" or not snapshot.viewer or snapshot.viewer == "" then
    return
  end
  local taken = {}
  for _, post in ipairs(session.comment_posts or {}) do
    if post.comment then
      taken[post.comment.id] = true
    end
  end
  for _, post in ipairs(session.comment_posts or {}) do
    if post.status == "failed" then
      for _, entry in ipairs(snapshot.timeline or {}) do
        local at = type(entry) == "table" and entry.kind == "comment" and entry.author == snapshot.viewer and M.iso_time(entry.created_at)
        -- GitHub's clock and this one may differ by a little.
        local same = at and entry.id and not taken[entry.id] and at >= post.created - 120
        if same and vim.trim((entry.body or ""):gsub("\r\n", "\n")) == post.body then
          taken[entry.id] = true
          post.status, post.error, post.comment = "posted", nil, entry
          if post.key then
            posts_file_set(session, post.key, nil)
          end
          break
        end
      end
    end
  end
end

-- Posting comments ------------------------------------------------------------------

---The comment that failed last, if any: c brings it back.
---@param session FathomPrSession
---@return fathom.OverviewPost|nil
function M.post_failed(session)
  local posts = session.comment_posts or {}
  for index = #posts, 1, -1 do
    if posts[index].status == "failed" then
      return posts[index]
    end
  end
  return nil
end

---Post a PR comment: it is in the conversation at once, marked posting, and
---settles when GitHub answers. A failure keeps the text for another try;
---passing that post as `retry` sends it again in place. Empty text on a
---retry drops the failed comment. A posted comment is also written into the
---cached snapshot's timeline. `on_settle(post)` runs when GitHub has
---answered (on the main loop).
---@param session FathomPrSession
---@param text string
---@param retry fathom.OverviewPost|nil
---@param on_settle fun(post: fathom.OverviewPost)|nil
---@return fathom.OverviewPost|nil post nil when nothing was sent
function M.comment_submit(session, text, retry, on_settle)
  session.comment_posts = session.comment_posts or {}
  local posts = session.comment_posts
  text = vim.trim(text or "")
  if text == "" then
    if retry then
      for index, post in ipairs(posts) do
        if post == retry then
          table.remove(posts, index)
          if post.key then
            posts_file_set(session, post.key, nil)
          end
          break
        end
      end
    end
    return nil
  end
  local post = retry
  if post and post.status ~= "failed" then
    post = nil
  end
  if not post then
    post = { body = text, status = "posting", created = os.time() }
    table.insert(posts, post)
  end
  if post.body ~= text then
    post.created = os.time()
  end
  post.body, post.status, post.error = text, "posting", nil
  post.key = post.key or string.format("%d-%d-%d", post.created, vim.uv.os_getpid(), vim.uv.hrtime())
  local function file_set(entry)
    local file_err = posts_file_set(session, post.key, entry)
    if file_err then
      notify("Could not keep the comment in a file until it is posted: " .. file_err, vim.log.levels.WARN)
    end
  end
  file_set({ body = text, created = post.created })
  local snapshot = session.snapshot or {}
  github.comment_post(snapshot.id, text, { host = session.repo and github.slug_host(session.repo.slug) }, function(err, comment)
    if err then
      post.status, post.error = "failed", one_line(err)
      file_set({ body = text, created = post.created, error = post.error })
    else
      post.status, post.comment = "posted", comment
      file_set(nil)
      -- Into the cache, so it shows after the review closes and before the
      -- next pull. Not having a cache to write to is fine.
      local slug = type(session.repo) == "table" and session.repo.slug or nil
      if slug and session.number then
        require("fathom.core.cache").cache_timeline_append(slug, session.number, comment)
      end
    end
    if on_settle then
      on_settle(post)
    end
  end)
  return post
end

-- The screen --------------------------------------------------------------------------

---@class fathom.OverviewScreen
---@field session FathomPrSession
---@field frame fathom.Frame
---@field items integer[]
---@field timer uv.uv_timer_t|nil
---@field frame_count integer
---@field ticks integer
---@field body_key string|nil what the body was last drawn from
---@field drawn_busy boolean|nil the last draw showed a pull or post running

---@type fathom.OverviewScreen|nil
local current = nil

---@return fathom.OverviewScreen|nil
function M._current()
  return current
end

---@param screen fathom.OverviewScreen
---@return boolean
local function busy(screen)
  if screen.session.refresh_running then
    return true
  end
  for _, post in ipairs(screen.session.comment_posts or {}) do
    if post.status == "posting" then
      return true
    end
  end
  return false
end

---What the body depends on, so it is repainted only when that changes (the
---cursor and scroll stay put otherwise).
---@param screen fathom.OverviewScreen
---@param view fathom.OverviewView
---@param width integer
---@return string
local function body_key(screen, view, width)
  local parts = { tostring(view.snapshot), tostring(width), tostring(math.floor(view.now / 60)) }
  for _, post in ipairs(view.posts) do
    table.insert(parts, post.status .. ":" .. #post.body)
    if post.status == "posting" then
      table.insert(parts, tostring(screen.frame_count))
    end
  end
  return table.concat(parts, "|")
end

---@param screen fathom.OverviewScreen
local function draw(screen)
  if not frame.frame_is_open(screen.frame) then
    return
  end
  local width = frame.width_for(screen.frame.opts)
  posts_reconcile(screen.session)
  local view = M.view_of(screen.session)
  screen.drawn_busy = busy(screen)
  local header = M.render_header(view, width, screen.frame_count)
  frame.canvas_paint(screen.frame.header_buf, header)
  local key = body_key(screen, view, width)
  if key ~= screen.body_key then
    local body = M.render_body(view, width, screen.frame_count)
    screen.items = body.items
    local cursor = vim.api.nvim_win_get_cursor(screen.frame.list_win)
    frame.canvas_paint(screen.frame.list_buf, body)
    pcall(vim.api.nvim_win_set_cursor, screen.frame.list_win, cursor)
    screen.body_key = key
  end
  -- Full height: the list takes all the editor gives it.
  frame.frame_resize(screen.frame, #header.lines, vim.o.lines)
end

---@param screen fathom.OverviewScreen
local function timer_stop(screen)
  if screen.timer then
    screen.timer:stop()
    if not screen.timer:is_closing() then
      screen.timer:close()
    end
    screen.timer = nil
  end
end

---@param screen fathom.OverviewScreen
---@param delta integer
local function jump(screen, delta)
  local row = vim.api.nvim_win_get_cursor(screen.frame.list_win)[1] - 1
  local target = nil
  if delta > 0 then
    for _, item in ipairs(screen.items) do
      if item > row then
        target = item
        break
      end
    end
  else
    for index = #screen.items, 1, -1 do
      if screen.items[index] < row then
        target = screen.items[index]
        break
      end
    end
  end
  if not target then
    return
  end
  vim.api.nvim_win_set_cursor(screen.frame.list_win, { target + 1, PAD })
  vim.cmd("normal! zt")
end

---@param screen fathom.OverviewScreen
local function scroll_to_end(screen)
  if not frame.frame_is_open(screen.frame) then
    return
  end
  local last = vim.api.nvim_buf_line_count(screen.frame.list_buf)
  pcall(vim.api.nvim_win_set_cursor, screen.frame.list_win, { last, PAD })
end

---GitHub did not take a comment, or did not say. Say so when the overview is
---not there to show it, and read the PR again: the comment may be there.
---@param session FathomPrSession
---@param post fathom.OverviewPost
local function post_settled(session, post)
  if current and current.session == session then
    draw(current)
  end
  if post.status ~= "failed" then
    return
  end
  local pr = require("fathom.pr")
  if pr.session == session then
    pr.refresh(session)
  end
  if current and current.session == session and frame.frame_is_open(current.frame) then
    return
  end
  local config = require("fathom.config")
  local key = config.keys(config.get().keymaps.overview)[1] or ":Fathom overview"
  notify(
    string.format("The comment on #%d was not posted: %s. It is kept: c in the overview (%s) tries again", session.number, post.error or "GitHub did not take it", key),
    vim.log.levels.WARN
  )
end

---Write a PR comment in a float: :w or :wq posts it and closes, :q! closes
---without posting (the text comes back with the next c). A comment that failed
---comes back for another try.
---@param screen fathom.OverviewScreen
function M.compose(screen)
  screen = screen or current
  if not screen or not frame.frame_is_open(screen.frame) then
    return
  end
  local session = screen.session
  local retry = M.post_failed(session)
  local posted, sent = false, nil
  ---@type fun()
  local close
  local writer = require("fathom.ui.compose").writer_new({
    name = "fathom://pr-" .. session.number .. "/comment",
    spot = table.concat({ session.repo.slug, "pr-" .. session.number, "comment" }, "\0"),
    text = retry and retry.body or nil,
    save = function(text)
      -- Once: the float closes after the first write, but :w|w writes twice.
      if posted then
        return true
      end
      posted = true
      sent = M.comment_submit(session, text, retry, function(post)
        post_settled(session, post)
      end)
      vim.schedule(function()
        close()
      end)
      return true
    end,
  })
  local buf = writer.buf
  vim.bo[buf].filetype = "markdown"
  local list = vim.api.nvim_win_get_config(screen.frame.list_win)
  local height = 8
  local title = retry and (" Retry comment on #" .. session.number .. " ") or (" Comment on #" .. session.number .. " ")
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = math.max(0, list.row + list.height - height - 2),
    col = list.col + PAD,
    width = math.max(20, math.min(list.width - PAD * 2, 84)),
    height = height,
    border = "rounded",
    title = { { title, "FloatTitle" } },
    footer = { { " :wq ", "FathomKey" }, { "posts  ", "FathomMuted" }, { ":q! ", "FathomKey" }, { "cancels ", "FathomMuted" } },
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  close = function()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if frame.frame_is_open(screen.frame) then
      vim.api.nvim_set_current_win(screen.frame.list_win)
    end
    draw(screen)
    if sent then
      scroll_to_end(screen)
    end
  end
  vim.cmd("startinsert")
end

---The PR's page on GitHub.
---@param session FathomPrSession
---@return string
function M.url_of(session)
  local snapshot = session.snapshot or {}
  if type(snapshot.url) == "string" and snapshot.url ~= "" then
    return snapshot.url
  end
  return string.format("%s/pull/%d", github.slug_url(session.repo.slug), session.number)
end

---@param screen fathom.OverviewScreen
local function keys_setup(screen)
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = screen.frame.list_buf, nowait = true })
  end
  map("q", function()
    frame.frame_close(screen.frame)
  end)
  map("]]", function()
    jump(screen, 1)
  end)
  map("[[", function()
    jump(screen, -1)
  end)
  map("c", function()
    M.compose(screen)
  end)
  map("R", function()
    require("fathom.pr").refresh(screen.session)
    draw(screen)
  end)
  map("gx", function()
    local ok, err = pcall(vim.ui.open, M.url_of(screen.session))
    if not ok then
      notify("Could not open the PR: " .. tostring(err), vim.log.levels.WARN)
    end
  end)
end

---Open the overview of the PR being reviewed.
function M.open()
  local session = require("fathom.pr").session
  if not session then
    notify("Not in a pull request review", vim.log.levels.WARN)
    return
  end
  if current and frame.frame_is_open(current.frame) then
    vim.api.nvim_set_current_win(current.frame.list_win)
    return
  end
  frame.highlights_setup()
  posts_load(session)
  ---@type fathom.OverviewScreen
  local screen = { session = session, items = {}, frame_count = 0, ticks = 0 }
  screen.frame = frame.frame_open({
    title = "Pull request",
    width = M.WIDTH,
    placement = "top",
    footer = {
      { " ]] [[ ", "FathomKey" }, { "next, previous  ", "FathomMuted" },
      { "c ", "FathomKey" }, { "comment  ", "FathomMuted" },
      { "R ", "FathomKey" }, { "refresh  ", "FathomMuted" },
      { "gx ", "FathomKey" }, { "open on GitHub  ", "FathomMuted" },
      { "q ", "FathomKey" }, { "close ", "FathomMuted" },
    },
    on_resize = function()
      screen.body_key = nil
      draw(screen)
    end,
    on_close = function()
      timer_stop(screen)
      if current == screen then
        current = nil
      end
    end,
  })
  vim.bo[screen.frame.list_buf].filetype = "fathom_overview"
  current = screen
  keys_setup(screen)
  draw(screen)
  pcall(vim.api.nvim_win_set_cursor, screen.frame.list_win, { 1, PAD })

  -- The spinner turns while a pull or a post runs; otherwise the "ago"
  -- texts are brought up to date now and then.
  screen.timer = vim.uv.new_timer()
  screen.timer:start(M.TICK_MS, M.TICK_MS, vim.schedule_wrap(function()
    if current ~= screen then
      return
    end
    screen.ticks = screen.ticks + 1
    local now_busy = busy(screen)
    if now_busy then
      screen.frame_count = screen.frame_count + 1
    end
    -- Also once after any draw that showed something running: R draws its
    -- spinner at once, and the pull can land before a tick sees it.
    if now_busy or screen.drawn_busy or screen.ticks % 50 == 0 then
      draw(screen)
    end
  end))
end

return M
