-- Versioned JSON files for the new core: reviews, their archive, and the PR
-- cache. Every file carries a `version`; every write goes to a temp file in
-- the same directory and is renamed into place, so a crash never leaves half
-- a file. A file this build cannot read (corrupt, or written by a newer
-- fathom) is reported, never overwritten; only the cache, which the next pull
-- fills again, asks for a corrupt one to be replaced.
--
-- lock_with keeps two Neovims from changing one file at once: a lock file
-- beside it, held for one read and write. A lock whose owner crashed is taken
-- over, and waiting for one is cut short, so neither holds up the editor.

local M = {}

---@type string|nil
local data_root_override = nil
---@type string|nil
local cache_root_override = nil

---Point the data and cache roots elsewhere (tests). nil restores stdpath.
---@param data_root string|nil
---@param cache_root string|nil
function M.roots_set(data_root, cache_root)
  data_root_override = data_root
  cache_root_override = cache_root
end

---@return string
function M.data_root()
  return data_root_override or (vim.fn.stdpath("data") .. "/fathom")
end

---@return string
function M.cache_root()
  return cache_root_override or (vim.fn.stdpath("cache") .. "/fathom")
end

-- A file name may be 255 bytes; the longest around a segment (a draft's
-- archive while it is a temp file) adds up to 55.
local SEGMENT_BYTES_MAX = 200

---Percent-encode everything outside [A-Za-z0-9_.-], and a leading dot, so a
---name is one safe path segment and two names never collide. A segment too
---long for a file name is cut, with "~" and a hash of the name at its end.
---@param name string
---@return string
local function segment_encode(name)
  local encoded = name:gsub("[^%w%-_.]", function(char)
    return string.format("%%%02X", char:byte())
  end)
  encoded = encoded:gsub("^%.", "%%2E")
  if #encoded <= SEGMENT_BYTES_MAX then
    return encoded
  end
  local hash = vim.fn.sha256(name):sub(1, 16)
  return encoded:sub(1, SEGMENT_BYTES_MAX - #hash - 1) .. "~" .. hash
end

---Filesystem-safe form of "owner/name", e.g. "tjmisko%2Ffathom-sandbox".
---@param repo string
---@return string|nil slug
---@return string|nil err
function M.repo_slug(repo)
  if type(repo) ~= "string" then
    return nil, "repo must be a string"
  end
  local owner, name = repo:match("^([^/]+)/([^/]+)$")
  if not owner or owner == "." or owner == ".." or name == "." or name == ".." then
    return nil, string.format("repo must look like owner/name, got %q", repo)
  end
  return segment_encode(repo)
end

---Filesystem-safe form of a branch name, e.g. "feat%2Ffoo".
---@param branch string
---@return string|nil
---@return string|nil err
function M.branch_slug(branch)
  if type(branch) ~= "string" or branch == "" then
    return nil, "branch must be a non-empty string"
  end
  return segment_encode(branch)
end

---@param n any
---@return boolean
local function pr_number_valid(n)
  return type(n) == "number" and n >= 1 and n == math.floor(n)
end

---@param repo string
---@return string|nil
---@return string|nil err
function M.review_dir(repo)
  local slug, err = M.repo_slug(repo)
  if not slug then
    return nil, err
  end
  return M.data_root() .. "/" .. slug
end

---@param repo string
---@param pr_number integer
---@return string|nil
---@return string|nil err
function M.review_pr_path(repo, pr_number)
  if not pr_number_valid(pr_number) then
    return nil, "pr number must be a positive integer"
  end
  local dir, err = M.review_dir(repo)
  if not dir then
    return nil, err
  end
  return string.format("%s/pr-%d.json", dir, pr_number)
end

---@param repo string
---@param branch string
---@return string|nil
---@return string|nil err
function M.review_local_path(repo, branch)
  local dir, err = M.review_dir(repo)
  if not dir then
    return nil, err
  end
  local branch_slug, branch_err = M.branch_slug(branch)
  if not branch_slug then
    return nil, branch_err
  end
  -- "local-foo.reviewed.json" holds the reviewed marks of the branch foo.
  branch_slug = branch_slug:gsub("%.reviewed$", "%%2Ereviewed")
  return string.format("%s/local-%s.json", dir, branch_slug)
end

---@param repo string
---@return string|nil
---@return string|nil err
function M.archive_dir(repo)
  local dir, err = M.review_dir(repo)
  if not dir then
    return nil, err
  end
  return dir .. "/archive"
end

---@param repo string
---@param pr_number integer
---@return string|nil
---@return string|nil err
function M.cache_pr_path(repo, pr_number)
  if not pr_number_valid(pr_number) then
    return nil, "pr number must be a positive integer"
  end
  local slug, err = M.repo_slug(repo)
  if not slug then
    return nil, err
  end
  return string.format("%s/%s/pr-%d.json", M.cache_root(), slug, pr_number)
end

---@param path string
---@return string|nil content
---@return string|nil err nil with nil content means the file is missing
local function file_read(path)
  local fd, open_err, open_code = vim.uv.fs_open(path, "r", 438)
  if not fd then
    if open_code == "ENOENT" then
      return nil, nil
    end
    return nil, string.format("could not open %s: %s", path, tostring(open_err))
  end
  local stat = vim.uv.fs_fstat(fd)
  local content = stat and vim.uv.fs_read(fd, stat.size, 0)
  vim.uv.fs_close(fd)
  if not content then
    return nil, "could not read " .. path
  end
  return content
end

---Read a versioned JSON file.
---A missing file gives nil, nil. A corrupt file, one without a version, or one
---newer than `version_supported` gives nil and an error; the file is left
---untouched.
---@param path string
---@param version_supported integer highest version this build understands
---@return table|nil data
---@return string|nil err
function M.json_read(path, version_supported)
  local content, read_err = file_read(path)
  if not content then
    return nil, read_err
  end
  local ok, data = pcall(vim.json.decode, content, { luanil = { object = true, array = true } })
  if not ok or type(data) ~= "table" then
    return nil, "corrupt file: " .. path
  end
  local version = data.version
  if type(version) ~= "number" or version < 1 or version ~= math.floor(version) then
    return nil, "no valid version in " .. path
  end
  if version > version_supported then
    return nil, string.format("%s was written by a newer fathom (version %d, this build reads %d)", path, version, version_supported)
  end
  return data
end

local temp_counter = 0

---Write `data` as JSON with `version` set, atomically: a temp file in the same
---directory, flushed, then renamed over the target. Refuses to replace a file
---it cannot read: written by a newer version, corrupt, or not opening.
---@param path string
---@param data table
---@param version integer
---@param opts { corrupt_replace: boolean|nil }|nil corrupt_replace: for a file that can be fetched again
---@return boolean|nil ok
---@return string|nil err
function M.json_write(path, data, version, opts)
  if type(data) ~= "table" then
    return nil, "data must be a table"
  end
  local existing, existing_err = file_read(path)
  if existing_err then
    return nil, existing_err
  end
  if existing then
    local ok, decoded = pcall(vim.json.decode, existing)
    if ok and type(decoded) == "table" and type(decoded.version) == "number" and decoded.version > version then
      return nil, string.format("%s was written by a newer fathom (version %d); not overwriting", path, decoded.version)
    end
    if not (ok and type(decoded) == "table") and not (opts and opts.corrupt_replace) then
      return nil, "corrupt file: " .. path .. "; not overwriting"
    end
  end

  local stamped = vim.tbl_extend("force", {}, data, { version = version })
  local encode_ok, json = pcall(vim.json.encode, stamped)
  if not encode_ok then
    return nil, "could not encode: " .. tostring(json)
  end

  local dir = vim.fs.dirname(path)
  local mkdir_ok = pcall(vim.fn.mkdir, dir, "p")
  if not mkdir_ok or vim.fn.isdirectory(dir) == 0 then
    return nil, "could not create " .. dir
  end
  temp_counter = temp_counter + 1
  local temp = string.format("%s/.%s.tmp-%d-%d", dir, vim.fs.basename(path), vim.uv.os_getpid(), temp_counter)

  local fd, open_err = vim.uv.fs_open(temp, "w", 420)
  if not fd then
    return nil, "could not write: " .. tostring(open_err)
  end
  local written = vim.uv.fs_write(fd, json, 0)
  local synced = written and vim.uv.fs_fsync(fd)
  vim.uv.fs_close(fd)
  if written ~= #json or not synced then
    vim.uv.fs_unlink(temp)
    return nil, "could not write " .. temp
  end
  local renamed, rename_err = vim.uv.fs_rename(temp, path)
  if not renamed then
    vim.uv.fs_unlink(temp)
    return nil, "could not rename into place: " .. tostring(rename_err)
  end
  return true
end

---@param path string
---@return boolean
function M.file_exists(path)
  return vim.uv.fs_stat(path) ~= nil
end

---@param path string
---@return boolean|nil ok
---@return string|nil err
function M.file_delete(path)
  if not M.file_exists(path) then
    return true
  end
  local ok, err = vim.uv.fs_unlink(path)
  if not ok then
    return nil, tostring(err)
  end
  return true
end

-- Locks ------------------------------------------------------------------------

-- How long to wait for another Neovim to finish its write. A write takes
-- milliseconds, so a longer wait means something is wrong.
M.LOCK_WAIT_MS = 1000
-- A lock this old is left over, whoever its owner is: process ids are reused,
-- and one from another machine cannot be checked.
M.LOCK_STALE_S = 10
-- A lock file without its owner's name in it: that Neovim died in between.
M.LOCK_UNNAMED_STALE_S = 2

local lock_counter = 0

---@param path string
---@param token string
---@return boolean|nil created
---@return string|nil err_code
---@return string|nil err
local function lock_create(path, token)
  local fd, err, code = vim.uv.fs_open(path, "wx", 420)
  if not fd then
    return nil, code, err
  end
  vim.uv.fs_write(fd, token, 0)
  vim.uv.fs_close(fd)
  return true
end

---Is the lock left over from a Neovim that is gone?
---@param path string
---@param stale_s integer|nil the age that makes it so whoever owns it; LOCK_STALE_S when nil
---@return boolean
local function lock_is_stale(path, stale_s)
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return false
  end
  local age = math.abs(os.time() - stat.mtime.sec)
  if age > (stale_s or M.LOCK_STALE_S) then
    return true
  end
  local pid, host = (file_read(path) or ""):match("^(%d+) (%S+) %d+$")
  if not pid then
    return age > M.LOCK_UNNAMED_STALE_S
  end
  if host ~= vim.uv.os_gethostname() then
    return false
  end
  local alive, _, code = vim.uv.kill(tonumber(pid), 0)
  return not alive and code == "ESRCH"
end

---Remove a stale lock. One Neovim at a time, checking again once alone:
---otherwise the second to notice would remove the lock the first just took.
---@param path string
---@param token string
---@param stale_s integer|nil
local function lock_stale_remove(path, token, stale_s)
  local guard = path .. ".stale"
  if not lock_create(guard, token) then
    local stat = vim.uv.fs_stat(guard)
    if stat and math.abs(os.time() - stat.mtime.sec) > M.LOCK_STALE_S then
      vim.uv.fs_unlink(guard)
    end
    return
  end
  if lock_is_stale(path, stale_s) then
    vim.uv.fs_unlink(path)
  end
  vim.uv.fs_unlink(guard)
end

---Run `fn` while holding the lock of `path` ("<path>.lock"), and give back
---what it returns. nil and an error when another Neovim keeps the lock longer
---than LOCK_WAIT_MS, or the lock cannot be made; `fn` has not run then. The
---lock is let go when `fn` errors. Not reentrant: `fn` must not lock the same
---path again.
---@param path string
---@param fn fun(): ...
---@return any ...
function M.lock_with(path, fn)
  local lock = path .. ".lock"
  pcall(vim.fn.mkdir, vim.fs.dirname(path), "p")
  lock_counter = lock_counter + 1
  local token = string.format("%d %s %d", vim.uv.os_getpid(), vim.uv.os_gethostname(), lock_counter)
  local deadline = vim.uv.hrtime() + M.LOCK_WAIT_MS * 1e6
  while true do
    local created, code, err = lock_create(lock, token)
    if created then
      break
    end
    if code ~= "EEXIST" then
      return nil, "could not lock " .. path .. ": " .. tostring(err)
    end
    if lock_is_stale(lock) then
      lock_stale_remove(lock, token)
    end
    if vim.uv.hrtime() > deadline then
      return nil, "another Neovim is writing " .. path .. "; try again"
    end
    -- uv.sleep, not vim.wait: no event may run in between. Uneven, so two
    -- Neovims that keep writing do not stay in step.
    vim.uv.sleep(1 + vim.uv.hrtime() % 8)
  end
  local results = vim.F.pack_len(pcall(fn))
  if file_read(lock) == token then
    vim.uv.fs_unlink(lock)
  end
  if not results[1] then
    error(results[2], 0)
  end
  return unpack(results, 2, results.n)
end

-- A claim outlasts any request; one this old was never let go.
M.CLAIM_STALE_S = 600

---Claim `path` ("<path>.claim") for work that takes a while and waits on the
---network, where lock_with is only for a write. Never waits.
---@param path string
---@return fun()|nil release let the claim go; safe to call twice
---@return string|nil err another Neovim has it
function M.claim_take(path)
  local claim = path .. ".claim"
  pcall(vim.fn.mkdir, vim.fs.dirname(path), "p")
  lock_counter = lock_counter + 1
  local token = string.format("%d %s %d", vim.uv.os_getpid(), vim.uv.os_gethostname(), lock_counter)
  if lock_is_stale(claim, M.CLAIM_STALE_S) then
    lock_stale_remove(claim, token, M.CLAIM_STALE_S)
  end
  local created, code, err = lock_create(claim, token)
  if not created then
    return nil, code == "EEXIST" and "another Neovim has it" or tostring(err)
  end
  return function()
    if file_read(claim) == token then
      vim.uv.fs_unlink(claim)
    end
  end
end

return M
