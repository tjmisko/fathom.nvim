-- PR snapshots read from GitHub, one file per PR, replaced whole on each
-- pull. The cache is what the screens draw from; it never touches reviews
-- (rule 2).

local storage = require("fathom.core.storage")

local M = {}

M.VERSION = 1

---@class fathom.CacheThread
---@field id string
---@field path string
---@field line integer|nil
---@field side "LEFT"|"RIGHT"|nil
---@field resolved boolean
---@field outdated boolean
---@field comments table[]

---@class fathom.Cache
---@field repo string
---@field pr integer
---@field fetched_at integer
---@field head_oid string
---@field title string
---@field body string
---@field state string
---@field author string
---@field base string
---@field head string
---@field is_cross_repository boolean|nil the head branch is a fork's; nil in a cache from before fathom asked
---@field head_repo string|nil owner/name the head branch is in; nil when unknown or deleted
---@field checks table[]
---@field reviews table[]
---@field threads fathom.CacheThread[]
---@field timeline table[]
---@field files table[]

local LIST_FIELDS = { "checks", "reviews", "threads", "timeline", "files" }
local STRING_FIELDS = { "title", "body", "state", "author", "base", "head" }

---Check and fill a snapshot: head_oid is required, text fields default to
---"", lists to {}. Wrong types are an error, not silently dropped.
---@param snapshot any
---@return table|nil
---@return string|nil err
local function snapshot_normalize(snapshot)
  if type(snapshot) ~= "table" then
    return nil, "snapshot must be a table"
  end
  if type(snapshot.head_oid) ~= "string" or snapshot.head_oid == "" then
    return nil, "snapshot needs a head_oid"
  end
  local normalized = vim.deepcopy(snapshot)
  for _, field in ipairs(STRING_FIELDS) do
    if normalized[field] == nil then
      normalized[field] = ""
    elseif type(normalized[field]) ~= "string" then
      return nil, string.format("snapshot %s must be a string", field)
    end
  end
  for _, field in ipairs(LIST_FIELDS) do
    if normalized[field] == nil then
      normalized[field] = {}
    elseif type(normalized[field]) ~= "table" then
      return nil, string.format("snapshot %s must be a list", field)
    end
  end
  return normalized
end

---Read the cached snapshot of a PR. nil, nil when there is none; nil and an
---error for a file that cannot be used (left on disk; the next pull replaces
---it).
---@param repo string
---@param pr_number integer
---@return fathom.Cache|nil
---@return string|nil err
function M.cache_read(repo, pr_number)
  local path, path_err = storage.cache_pr_path(repo, pr_number)
  if not path then
    return nil, path_err
  end
  local data, err = storage.json_read(path, M.VERSION)
  if not data then
    return nil, err
  end
  if type(data.fetched_at) ~= "number" then
    return nil, path .. ": snapshot has no fetched_at"
  end
  local snapshot, invalid = snapshot_normalize(data)
  if not snapshot then
    return nil, string.format("%s: %s", path, invalid)
  end
  snapshot.version = nil
  return snapshot
end

---Replace a PR's snapshot whole, stamped with `fetched_at`.
---@param repo string
---@param pr_number integer
---@param snapshot table what the pull returned
---@param now integer|nil fetched_at, default os.time()
---@return fathom.Cache|nil the stored snapshot
---@return string|nil err
function M.cache_replace(repo, pr_number, snapshot, now)
  local path, path_err = storage.cache_pr_path(repo, pr_number)
  if not path then
    return nil, path_err
  end
  local normalized, invalid = snapshot_normalize(snapshot)
  if not normalized then
    return nil, invalid
  end
  normalized.repo = repo
  normalized.pr = pr_number
  normalized.fetched_at = now or os.time()
  local ok, err = storage.json_write(path, normalized, M.VERSION, { corrupt_replace = true })
  if not ok then
    return nil, err
  end
  return normalized
end

---Add an entry GitHub has accepted (a PR comment posted from the overview)
---to the end of the cached snapshot's timeline, so it shows before the next
---pull. Not a pull: fetched_at stays, and the next pull replaces the
---snapshot whole as always. An entry whose id is there already is not added
---again.
---@param repo string
---@param pr_number integer
---@param entry table a timeline entry with a non-empty string `id`
---@return fathom.Cache|nil the stored snapshot
---@return string|nil err
function M.cache_timeline_append(repo, pr_number, entry)
  if type(entry) ~= "table" or type(entry.id) ~= "string" or entry.id == "" then
    return nil, "a timeline entry needs an id"
  end
  local snapshot, err = M.cache_read(repo, pr_number)
  if not snapshot then
    return nil, err or "no cached snapshot"
  end
  for _, existing in ipairs(snapshot.timeline) do
    if type(existing) == "table" and existing.id == entry.id then
      return snapshot
    end
  end
  table.insert(snapshot.timeline, vim.deepcopy(entry))
  local path = assert(storage.cache_pr_path(repo, pr_number))
  local ok, write_err = storage.json_write(path, snapshot, M.VERSION)
  if not ok then
    return nil, write_err
  end
  return snapshot
end

---Seconds since the snapshot was fetched; never negative.
---@param snapshot fathom.Cache
---@param now integer|nil
---@return integer
function M.cache_age(snapshot, now)
  return math.max(0, (now or os.time()) - (snapshot.fetched_at or 0))
end

return M
