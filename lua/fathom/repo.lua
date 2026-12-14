-- The repository fathom works in, asked synchronously: its root, paths
-- relative to it, and the branches and commits a local review can pick.
-- Everything slow or networked goes through git.lua instead.
local M = {}

---Separates fields in git's formatted output; never part of a ref name,
---a date or (in practice) a subject.
local FIELD_SEPARATOR = "\31"

---Lines git prints for `args`, run in `dir` (the cwd when nil); nil when git
---fails.
---@param dir string|nil
---@param args string[]
---@return string[]|nil
local function git_lines(dir, args)
  local cmd = { "git" }
  if dir then
    vim.list_extend(cmd, { "-C", dir })
  end
  vim.list_extend(cmd, args)
  local ok, result = pcall(function()
    return vim.system(cmd, { text = true }):wait()
  end)
  if not ok or result.code ~= 0 then
    return nil
  end
  return vim.split(result.stdout or "", "\n", { trimempty = true })
end

---`path` without a leading "./" or trailing slashes, as drafts store it.
---@param path string|nil
---@return string|nil
function M.path_clean(path)
  if not path then
    return nil
  end
  local cleaned = path:gsub("^%./", ""):gsub("/+$", "")
  return cleaned
end

---@type table<string, string|false> root by directory; false: not in a repository
local root_by_dir = {}

---The top of the work tree `dir` (default: the cwd) is in, symlinks resolved;
---nil outside a repository. Cached per directory.
---@param dir string|nil
---@return string|nil
function M.root(dir)
  dir = dir or vim.fn.getcwd()
  local known = root_by_dir[dir]
  if known ~= nil then
    return known or nil
  end
  local lines = git_lines(dir, { "rev-parse", "--show-toplevel" })
  local top = lines and lines[1]
  local root = top and (vim.uv.fs_realpath(top) or top) or false
  root_by_dir[dir] = root
  return root or nil
end

---`path` relative to the root of the cwd's repository; nil for the root
---itself, for a path outside it, or when there is no repository.
---@param path string|nil
---@return string|nil
function M.path_relative(path)
  if not path or path == "" then
    return nil
  end
  local root = M.root()
  if not root then
    return nil
  end
  local absolute = vim.fn.fnamemodify(path, ":p")
  absolute = vim.uv.fs_realpath(absolute) or absolute
  local prefix = root .. "/"
  if absolute:sub(1, #prefix) ~= prefix then
    return nil
  end
  return M.path_clean(absolute:sub(#prefix + 1))
end

---The branch checked out in `dir` (default: the cwd); nil when HEAD is
---detached or there is no repository.
---@param dir string|nil
---@return string|nil
function M.branch_current(dir)
  local lines = git_lines(dir, { "rev-parse", "--abbrev-ref", "HEAD" })
  local name = lines and lines[1]
  if not name or name == "HEAD" then
    return nil
  end
  return name
end

---Whether `name` is what the working tree holds: the branch checked out, or
---its upstream (origin/feature while on feature).
---@param name string
---@param dir string|nil
---@return boolean
function M.branch_is_checked_out(name, dir)
  if name == M.branch_current(dir) then
    return true
  end
  local upstream = git_lines(dir, { "rev-parse", "--abbrev-ref", "@{upstream}" })
  return upstream ~= nil and upstream[1] == name
end

---Whether `ref` names a commit.
---@param ref string
---@param dir string|nil
---@return boolean
function M.ref_exists(ref, dir)
  return git_lines(dir, { "rev-parse", "--verify", "--quiet", "--end-of-options", ref .. "^{commit}" }) ~= nil
end

---What a branch review compares against when none is named: `configured`
---when given, else origin/HEAD, main or master, the first that exists.
---@param configured string|nil
---@param dir string|nil
---@return string|nil
function M.base_default(configured, dir)
  if configured and configured ~= "" then
    return configured
  end
  local origin_head = git_lines(dir, { "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD" })
  if origin_head and origin_head[1] and M.ref_exists(origin_head[1], dir) then
    return origin_head[1]
  end
  for _, candidate in ipairs({ "main", "master" }) do
    if M.ref_exists(candidate, dir) then
      return candidate
    end
  end
  return nil
end

---@class fathom.RepoBranch
---@field name string short ref name (main, origin/main)
---@field date string relative date of its last commit
---@field subject string subject of its last commit
---@field current boolean checked out now

---Local and remote branches, the checked-out one first and the rest by their
---last commit, newest first. Remote HEAD pointers are left out.
---@param root string
---@return fathom.RepoBranch[]
function M.branches_list(root)
  local format = table.concat({ "%(refname)", "%(refname:short)", "%(committerdate:relative)", "%(subject)" }, "%1f")
  local lines = git_lines(root, { "for-each-ref", "--sort=-committerdate", "--format=" .. format, "refs/heads", "refs/remotes" })
  if not lines then
    return {}
  end
  local name_current = M.branch_current(root)
  local branches_current, branches_other = {}, {}
  for _, line in ipairs(lines) do
    local fields = vim.split(line, FIELD_SEPARATOR, { plain = true })
    local ref_full, name = fields[1], fields[2]
    local is_remote_head = ref_full:match("^refs/remotes/.+/HEAD$") ~= nil
    if name and name ~= "" and not is_remote_head then
      local branch = {
        name = name,
        date = fields[3] or "",
        subject = fields[4] or "",
        current = name == name_current,
      }
      table.insert(branch.current and branches_current or branches_other, branch)
    end
  end
  return vim.list_extend(branches_current, branches_other)
end

---@class fathom.RepoCommit
---@field hash string
---@field hash_short string
---@field author string
---@field date string relative
---@field subject string

---The last `limit` commits reachable from HEAD, newest first.
---@param root string
---@param limit integer
---@param revisions string[]|nil more arguments for git log, e.g. a range; default HEAD
---@return fathom.RepoCommit[]
function M.commits_list(root, limit, revisions)
  local format = table.concat({ "%H", "%h", "%an", "%cr", "%s" }, "%x1f")
  local args = { "log", "--format=" .. format, "-n", tostring(limit) }
  vim.list_extend(args, revisions or {})
  local lines = git_lines(root, args)
  if not lines then
    return {}
  end
  local commits = {}
  for _, line in ipairs(lines) do
    local fields = vim.split(line, FIELD_SEPARATOR, { plain = true })
    if #fields >= 5 then
      table.insert(commits, {
        hash = fields[1],
        hash_short = fields[2],
        author = fields[3],
        date = fields[4],
        subject = fields[5],
      })
    end
  end
  return commits
end

return M
