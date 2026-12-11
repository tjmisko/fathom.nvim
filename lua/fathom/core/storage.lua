-- Versioned JSON files for the new core: reviews, their archive, and the PR
-- cache. Every file carries a `version`; every write goes to a temp file in
-- the same directory and is renamed into place, so a crash never leaves half
-- a file. A file this build cannot read (corrupt, or written by a newer
-- fathom) is reported, never overwritten.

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

---Percent-encode everything outside [A-Za-z0-9_.-], and a leading dot, so a
---name is one safe path segment and two names never collide.
---@param name string
---@return string
local function segment_encode(name)
  local encoded = name:gsub("[^%w%-_.]", function(char)
    return string.format("%%%02X", char:byte())
  end)
  return (encoded:gsub("^%.", "%%2E"))
end

---Filesystem-safe form of "owner/name", e.g. "tjmisko%2Ffathom-ops".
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
  local fd = vim.uv.fs_open(path, "r", 438)
  if not fd then
    return nil, nil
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
---written by a newer version.
---@param path string
---@param data table
---@param version integer
---@return boolean|nil ok
---@return string|nil err
function M.json_write(path, data, version)
  if type(data) ~= "table" then
    return nil, "data must be a table"
  end
  local existing = file_read(path)
  if existing then
    local ok, decoded = pcall(vim.json.decode, existing)
    if ok and type(decoded) == "table" and type(decoded.version) == "number" and decoded.version > version then
      return nil, string.format("%s was written by a newer fathom (version %d); not overwriting", path, decoded.version)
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

return M
