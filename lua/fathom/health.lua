-- :checkhealth fathom: Neovim, git, codediff.nvim and the parts of its API
-- fathom calls, and where exports go.
local M = {}

-- Neovim 0.9 has only the report_* names.
local report = {
  start = vim.health.start or vim.health.report_start,
  ok = vim.health.ok or vim.health.report_ok,
  warn = vim.health.warn or vim.health.report_warn,
  error = vim.health.error or vim.health.report_error,
  info = vim.health.info or vim.health.report_info,
}

---The functions of `module_name` that are missing; all of them when the
---module cannot be loaded.
---@param module_name string
---@param function_names string[]
---@return string[]
function M.functions_missing(module_name, function_names)
  local loaded, module = pcall(require, module_name)
  if not loaded or type(module) ~= "table" then
    return function_names
  end
  return vim.tbl_filter(function(name)
    return type(module[name]) ~= "function"
  end, function_names)
end

---Report `module_name` complete, or an error naming what it lacks.
---@param module_name string
---@param function_names string[]
---@param consequence string what breaks without them
local function api_check(module_name, function_names, consequence)
  local missing = M.functions_missing(module_name, function_names)
  if #missing == 0 then
    report.ok(module_name .. " API")
    return
  end
  report.error(module_name .. " is missing: " .. table.concat(missing, ", "), { consequence .. ". Update codediff.nvim and fathom.nvim to their latest releases" })
end

local function codediff_check()
  if not pcall(require, "codediff") then
    report.error("codediff.nvim not found", { "Install esmuellert/codediff.nvim: fathom.nvim shows its diffs" })
    return
  end
  local version_known, version_module = pcall(require, "codediff.version")
  report.ok("codediff.nvim " .. (version_known and version_module.VERSION or "(unknown version)"))

  -- codediff has renamed these before: get_paths' return shape (July 2026),
  -- get_explorer to get_panel (4.0.6).
  api_check("codediff.ui.lifecycle", { "get_session", "get_buffers", "get_paths", "get_windows", "get_git_context" }, "Reviews will not open")
  local keymap_missing = M.functions_missing("codediff.ui.lifecycle", { "set_tab_keymap", "del_buf_keymap" })
  if #keymap_missing > 0 then
    report.warn("codediff's keymaps cannot be changed for a review", { "Its q, t and others will cover Vim's keys in the diff. Update codediff.nvim" })
  end
  local panel_missing = M.functions_missing("codediff.ui.lifecycle", { "get_panel" })
  local explorer_missing = M.functions_missing("codediff.ui.lifecycle", { "get_explorer" })
  if #panel_missing > 0 and #explorer_missing > 0 then
    report.error("codediff exposes neither get_panel nor get_explorer", { "Moving between files and reviewed marks will not work. Update codediff.nvim" })
  else
    report.ok("codediff file panel accessor")
  end
  api_check("codediff.ui.explorer", { "navigate_next", "navigate_prev", "toggle_visibility" }, "Moving between files will not work")
  api_check("codediff.ui.explorer.tree", { "get_all_files" }, "Going to a draft from the list will not work")

  local has_config, codediff_config = pcall(require, "codediff.config")
  local explorer_options = has_config and codediff_config.options and codediff_config.options.explorer
  local formatter_custom = explorer_options and explorer_options.formatters and type(explorer_options.formatters.file) == "function"
  local formatter_default_missing = #M.functions_missing("codediff.ui.explorer.formatters", { "file" }) > 0
  if not explorer_options or (formatter_default_missing and not formatter_custom) then
    report.warn("codediff file panel formatters not found", { "The file panel will show no reviewed marks or hunk counts. Update codediff.nvim" })
    return
  end
  report.ok("codediff file panel formatters")
end

local function export_check()
  local export = require("fathom.config").get().export or {}
  if export.clipboard == false then
    report.info("export.clipboard is off")
  elseif vim.fn.has("clipboard") == 1 then
    local provider = type(vim.g.clipboard) == "table" and vim.g.clipboard.name or nil
    report.ok(provider and ("clipboard provider: " .. provider) or "clipboard provider")
  else
    report.warn("no clipboard provider: exports will not reach the system clipboard", { "See :help clipboard, or set export.clipboard = false and use export.on_export" })
  end
  if type(export.on_export) == "function" then
    report.info("export.on_export callback configured")
  end
end

local function neovim_check()
  local version = vim.version()
  if vim.fn.has("nvim-0.10") == 0 then
    report.error("Neovim 0.10 or later is required")
    return
  end
  report.ok(string.format("Neovim %d.%d.%d", version.major, version.minor, version.patch))
end

local function git_check()
  if vim.fn.executable("git") ~= 1 then
    report.error("git not found in PATH")
    return
  end
  local git_version = vim.system({ "git", "--version" }, { text = true }):wait()
  report.ok(vim.trim(git_version.stdout or "git"))
  local root = require("fathom.repo").root()
  if not root then
    report.info("not in a git repository (run :Fathom from one)")
    return
  end
  report.ok("git repository: " .. root)
end

---:checkhealth's entry point.
function M.check()
  report.start("fathom.nvim")
  neovim_check()
  git_check()
  codediff_check()
  export_check()
end

return M
