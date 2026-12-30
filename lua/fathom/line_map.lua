-- Buffer lines and stored lines. A draft or thread is stored on lines of one
-- version of its file: the commit under review, or for a working-tree review
-- the file on disk. Review buffers are editable, so the line the cursor is
-- on is not always the line of that version. Everything that turns one into
-- the other asks here: adding, looking up, moving, drawing, navigating.
--
-- A map is the diff between the stored text and the buffer's text. It is
-- kept per buffer until either changes, so a redraw costs nothing.
--
-- Drafts on the working tree are also tracked with extmarks: an edited line
-- is no longer in the diff's unchanged part, but its mark is still on it.
local M = {}

local ns_track = vim.api.nvim_create_namespace("fathom_track")
M.namespace_track = ns_track

-- The files on disk, as review_local.WORKTREE.
M.WORKTREE = "WORKTREE"
-- How long an answer that may change (a failed read, a revision that is not
-- a full hash) is reused.
M.RETRY_MS = 2000
-- Files of commits kept, to bound memory.
M.BLOBS_MAX = 64

---The version of a file that lines are stored on.
---@class fathom.LinePlace
---@field root string the checkout
---@field rev string a commit, or WORKTREE
---@field path string relative to the root

---@class fathom.LineHunk
---@field stored integer first stored line of the hunk (where it would be, when none)
---@field stored_count integer
---@field shown integer first buffer line of the hunk
---@field shown_count integer

---Why there is no map: the file is not in that commit, or git or the disk
---could not say.
---@alias fathom.LineMapError "missing"|"unreadable"

---The checkout the review open now reads its files from; without a review,
---the cwd's repository.
---@return string|nil
function M.root_current()
  local session = require("fathom.drafts").session_active()
  return session and session.worktree or require("fathom.repo").root()
end

---What the lines of `path` on `side` are lines of, for a buffer showing that
---side. nil when the buffer shows the stored version itself: the old side is
---a commit's file nobody edits. One exception: the old pane of a partly
---staged file shows the index, while a working-tree review's old side is HEAD.
---@param buf integer
---@param root string
---@param path string
---@param side "LEFT"|"RIGHT"
---@param rev string|nil
---@return fathom.LinePlace|nil
function M.place_of(buf, root, path, side, rev)
  if side ~= "LEFT" then
    return rev and { root = root, rev = rev, path = path } or nil
  end
  local session = require("fathom.drafts").session_active()
  local shows_index = vim.api.nvim_buf_get_name(buf):match("^codediff:///.*///:%d:?/") ~= nil
  if session and session.kind == "local" and session.base == "HEAD" and shows_index then
    return { root = root, rev = "HEAD", path = path }
  end
  return nil
end

-- Text of the stored version ------------------------------------------------------

---Lines as they compare with a buffer's: without the line ends and byte
---order mark Neovim keeps out of buffers.
---@param text string
---@param encoding string|nil the buffer's 'fileencoding'
---@return string normalized every line ended by a newline
local function text_normalize(text, encoding)
  if encoding and encoding ~= "" and encoding ~= "utf-8" then
    text = vim.iconv(text, encoding, "utf-8") or text
  end
  text = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n"):gsub("\r$", "")
  if text ~= "" and text:sub(-1) ~= "\n" then
    text = text .. "\n"
  end
  return text
end

---@param buf integer
---@return string
local function buffer_text(buf)
  return text_normalize(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") .. "\n")
end

---@class fathom.LineBlob
---@field text string|nil
---@field err fathom.LineMapError|nil
---@field at integer when it was read (vim.uv.now)
---@field keep boolean a file of a commit never changes

---@type table<string, fathom.LineBlob>
local blobs = {}
local blobs_count = 0

---@param root string
---@param args string[]
---@return string|nil stdout nil when git fails
local function git_out(root, args)
  local ok, result = pcall(function()
    return vim.system(vim.list_extend({ "git", "-C", root }, args)):wait(10000)
  end)
  if not ok or result.code ~= 0 then
    return nil
  end
  return result.stdout or ""
end

---A file as a commit has it. Local git only.
---@param place fathom.LinePlace
---@return fathom.LineBlob
local function blob_read(place)
  local key = place.root .. "\0" .. place.rev .. "\0" .. place.path
  local known = blobs[key]
  if known and (known.keep or vim.uv.now() - known.at < M.RETRY_MS) then
    return known
  end
  local text = git_out(place.root, { "cat-file", "blob", place.rev .. ":" .. place.path })
  local err = nil
  if not text then
    err = git_out(place.root, { "cat-file", "-e", place.rev .. "^{commit}" }) and "missing" or "unreadable"
  end
  if not known then
    if blobs_count >= M.BLOBS_MAX then
      blobs, blobs_count = {}, 0
    end
    blobs_count = blobs_count + 1
  end
  local is_hash = place.rev:match("^%x+$") ~= nil and #place.rev >= 40
  blobs[key] = { text = text, err = err, at = vim.uv.now(), keep = is_hash and err ~= "unreadable" }
  return blobs[key]
end

-- The map ---------------------------------------------------------------------------

---@param stored string
---@param shown string
---@return fathom.LineHunk[]
local function hunks_between(stored, shown)
  -- An empty file is one empty line in a buffer.
  if stored == shown or (stored == "" and shown == "\n") then
    return {}
  end
  local hunks = {}
  local diff = vim.text and vim.text.diff or vim.diff
  for _, hunk in ipairs(diff(stored, shown, { result_type = "indices" }) --[[@as integer[][] ]]) do
    -- With no lines on one side, git names the line before.
    table.insert(hunks, {
      stored = hunk[2] == 0 and hunk[1] + 1 or hunk[1],
      stored_count = hunk[2],
      shown = hunk[4] == 0 and hunk[3] + 1 or hunk[3],
      shown_count = hunk[4],
    })
  end
  return hunks
end

---@class fathom.LineMapCached
---@field tick integer
---@field source any what the stored text was: the blob, or the file's stamp
---@field hunks fathom.LineHunk[]

---@type table<integer, table<string, fathom.LineMapCached>>
local maps = {}

---@param buf integer
---@param place fathom.LinePlace
---@return fathom.LineHunk[]|nil hunks where the two differ, in order
---@return fathom.LineMapError|nil err
function M.map(buf, place)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local key = place.rev .. "\0" .. place.root .. "\0" .. place.path
  local cached = maps[buf] and maps[buf][key]
  local source, text
  if place.rev == M.WORKTREE then
    local path = place.root .. "/" .. place.path
    local stat = vim.uv.fs_stat(path)
    if not stat then
      -- Never written: the buffer is all there is.
      return {}
    end
    source = string.format("%d.%d.%d", stat.mtime.sec, stat.mtime.nsec, stat.size)
    if cached and cached.tick == tick and cached.source == source then
      return cached.hunks
    end
    local file = io.open(path, "rb")
    text = file and file:read("*a")
    if file then
      file:close()
    end
    if not text then
      return nil, "unreadable"
    end
  else
    local blob = blob_read(place)
    if not blob.text then
      return nil, blob.err
    end
    source, text = blob, blob.text
    if cached and cached.tick == tick and cached.source == source then
      return cached.hunks
    end
  end
  local hunks = hunks_between(text_normalize(text, vim.bo[buf].fileencoding), buffer_text(buf))
  if not maps[buf] then
    maps[buf] = {}
    vim.api.nvim_create_autocmd("BufUnload", {
      buffer = buf,
      once = true,
      callback = function()
        maps[buf] = nil
      end,
    })
  end
  maps[buf][key] = { tick = tick, source = source, hunks = hunks }
  return hunks
end

---Take a line through the hunks. A line inside one has no counterpart: it
---gets the nearest, and `exact` false.
---@param hunks fathom.LineHunk[]
---@param line integer
---@param to "stored"|"shown"
---@return integer line
---@return boolean exact
local function line_through(hunks, line, to)
  local from = to == "shown" and "stored" or "shown"
  local delta = 0
  for _, hunk in ipairs(hunks) do
    local offset = line - hunk[from]
    if offset < 0 then
      break
    end
    if offset < hunk[from .. "_count"] then
      return math.max(1, hunk[to] + math.min(offset, hunk[to .. "_count"] - 1)), false
    end
    delta = hunk[to] + hunk[to .. "_count"] - hunk[from] - hunk[from .. "_count"]
  end
  return line + delta, true
end

---The stored lines that buffer lines `first`..`last` are. Every one of them
---must be a stored line: nil and "edited" when one exists only in the buffer.
---@param buf integer
---@param place fathom.LinePlace|nil nil: the buffer is the stored version
---@param first integer
---@param last integer
---@return integer|nil first
---@return integer|string last or why not: "edited", or a fathom.LineMapError
function M.stored(buf, place, first, last)
  if not place then
    return first, last
  end
  local hunks, err = M.map(buf, place)
  if not hunks then
    return nil, err --[[@as string]]
  end
  for _, hunk in ipairs(hunks) do
    if hunk.shown_count > 0 and hunk.shown <= last and hunk.shown + hunk.shown_count > first then
      return nil, "edited"
    end
  end
  return (line_through(hunks, first, "stored")), (line_through(hunks, last, "stored"))
end

---The buffer lines that stored lines `first`..`last` are on now, always
---inside the buffer: a line edited or deleted since gives the nearest one.
---`known` is false when there is no map, and the lines are as stored.
---@param buf integer
---@param place fathom.LinePlace|nil
---@param first integer
---@param last integer
---@return integer first
---@return integer last
---@return boolean known
function M.shown(buf, place, first, last)
  local hunks = place and M.map(buf, place) or nil
  if hunks then
    first, last = line_through(hunks, first, "shown"), line_through(hunks, last, "shown")
  end
  local count = vim.api.nvim_buf_line_count(buf)
  first = math.max(1, math.min(first, count))
  return first, math.max(first, math.min(last, count)), place == nil or hunks ~= nil
end

---The lines of the file on disk that lines `first`..`last` of a commit's
---file are on; as given when either cannot be read.
---@param place fathom.LinePlace
---@param first integer
---@param last integer
---@return integer first
---@return integer last
function M.on_disk(place, first, last)
  local blob = blob_read(place)
  local file = io.open(place.root .. "/" .. place.path, "rb")
  local text = file and file:read("*a")
  if file then
    file:close()
  end
  if not blob.text or not text then
    return first, last
  end
  local hunks = hunks_between(text_normalize(blob.text), text_normalize(text))
  first, last = line_through(hunks, first, "shown"), line_through(hunks, last, "shown")
  return first, math.max(first, last)
end

-- Tracking --------------------------------------------------------------------------

---@class fathom.LineTrack
---@field line integer the stored lines it was put on for
---@field line_end integer|nil
---@field start integer extmark
---@field stop integer|nil extmark

---@type table<integer, table<string, fathom.LineTrack>> by buffer and draft id
local tracks = {}
---@type table<integer, true>
local reload_watched = {}

---@param buf integer
---@param mark_id integer|nil
---@return integer|nil line
local function mark_line(buf, mark_id)
  local row = mark_id and vim.api.nvim_buf_get_extmark_by_id(buf, ns_track, mark_id, {})[1]
  return row and row + 1 or nil
end

---The lines a draft's marks are on; nil when they are not for the lines it
---is stored on now.
---@param buf integer
---@param id string
---@param line integer
---@param line_end integer|nil
---@return integer|nil first
---@return integer|nil last
local function track_read(buf, id, line, line_end)
  local track = tracks[buf] and tracks[buf][id]
  if not track or track.line ~= line or track.line_end ~= line_end then
    return nil
  end
  local first = mark_line(buf, track.start)
  if not first then
    return nil
  end
  return first, math.max(first, mark_line(buf, track.stop) or first)
end

---Where a draft's lines are in the buffer now. In a buffer with unwritten
---changes its marks know best; else the map says.
---@param buf integer
---@param place fathom.LinePlace|nil
---@param draft fathom.Draft with a line anchor
---@return integer first
---@return integer last
function M.draft_shown(buf, place, draft)
  local line, line_end = draft.anchor.line, draft.anchor.line_end
  if place and place.rev == M.WORKTREE and vim.bo[buf].modified then
    local first, last = track_read(buf, draft.id, line, line_end)
    if first then
      return first, last --[[@as integer]]
    end
  end
  local first, last = M.shown(buf, place, line, line_end or line)
  return first, last
end

---Reading a file again moves every mark in its buffer to one place; they say
---nothing after that, so forget them and draw again.
---@param buf integer
local function reload_watch(buf)
  if reload_watched[buf] then
    return
  end
  reload_watched[buf] = vim.api.nvim_buf_attach(buf, false, {
    on_reload = function()
      tracks[buf] = nil
      vim.schedule(function()
        require("fathom.ui.signs").refresh()
      end)
    end,
    on_detach = function()
      reload_watched[buf] = nil
      tracks[buf] = nil
    end,
  }) or nil
end

---Mark where `drafts` are, so tracks_read can say where edits took them.
---Drafts tracked before and not in the list are dropped.
---@param buf integer
---@param entries { draft: fathom.Draft, first: integer, last: integer }[]
function M.track(buf, entries)
  if #entries == 0 and not tracks[buf] then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns_track, 0, -1)
  tracks[buf] = {}
  reload_watch(buf)
  for _, entry in ipairs(entries) do
    local anchor = entry.draft.anchor
    tracks[buf][entry.draft.id] = {
      line = anchor.line,
      line_end = anchor.line_end,
      start = vim.api.nvim_buf_set_extmark(buf, ns_track, entry.first - 1, 0, {}),
      stop = entry.last > entry.first and vim.api.nvim_buf_set_extmark(buf, ns_track, entry.last - 1, 0, {}) or nil,
    }
  end
end

---Where every tracked draft is now, by id, for a buffer just written. A range
---whose lines were deleted down to one is a single line.
---@param buf integer
---@return table<string, { line: integer, line_end: integer|nil }>
function M.tracks_read(buf)
  local out = {}
  if not vim.api.nvim_buf_is_valid(buf) then
    return out
  end
  for id, track in pairs(tracks[buf] or {}) do
    local first, last = track_read(buf, id, track.line, track.line_end)
    if first then
      out[id] = { line = first, line_end = last > first and last or nil }
    end
  end
  return out
end

---Follow lines `first`..`last` of a buffer from now on (a comment being
---written). The function returned gives the lines they are on, nil once the
---buffer is gone, and stops following.
---@param buf integer
---@param first integer
---@param last integer
---@return fun(): integer|nil, integer|nil
function M.follow(buf, first, last)
  local ns = vim.api.nvim_create_namespace("fathom_follow")
  local start = vim.api.nvim_buf_set_extmark(buf, ns, first - 1, 0, {})
  local stop = vim.api.nvim_buf_set_extmark(buf, ns, last - 1, 0, {})
  return function()
    if not vim.api.nvim_buf_is_loaded(buf) then
      return nil
    end
    local row_first = vim.api.nvim_buf_get_extmark_by_id(buf, ns, start, {})[1]
    local row_last = vim.api.nvim_buf_get_extmark_by_id(buf, ns, stop, {})[1]
    vim.api.nvim_buf_del_extmark(buf, ns, start)
    vim.api.nvim_buf_del_extmark(buf, ns, stop)
    if not row_first or not row_last then
      return nil
    end
    return row_first + 1, math.max(row_first, row_last) + 1
  end
end

---Forget every track and map, and take the marks off their buffers.
function M.clear()
  for buf in pairs(tracks) do
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, ns_track, 0, -1)
    end
  end
  tracks, maps = {}, {}
end

return M
