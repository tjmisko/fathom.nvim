local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

-- Run the check with vim.health's reporters replaced by recorders, so the
-- test doesn't depend on how :checkhealth renders (nightly does it async).
local function run_check()
  local lines = {}
  local health = vim.health
  local saved = {}
  for _, name in ipairs({ "start", "ok", "warn", "error", "info", "report_start", "report_ok", "report_warn", "report_error", "report_info" }) do
    saved[name] = health[name]
  end
  local function record(level)
    return function(msg)
      table.insert(lines, level .. " " .. msg)
    end
  end
  health.start, health.report_start = record("START"), record("START")
  health.ok, health.report_ok = record("OK"), record("OK")
  health.warn, health.report_warn = record("WARNING"), record("WARNING")
  health.error, health.report_error = record("ERROR"), record("ERROR")
  health.info, health.report_info = record("INFO"), record("INFO")

  package.loaded["fathom.health"] = nil -- it binds the reporters at load time
  local ok, err = pcall(function()
    require("fathom.health").check()
  end)
  for name, fn in pairs(saved) do
    health[name] = fn
  end
  package.loaded["fathom.health"] = nil
  if not ok then
    error(err)
  end
  return table.concat(lines, "\n")
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      require("fathom.config").setup()
    end,
  },
})

-- The unit runner has no codediff on the runtimepath, so the report must say
-- so instead of erroring out.
T["should report codediff missing as an error when it is not installed"] = function()
  local report = run_check()
  expect_match(report, "OK Neovim %d+%.%d+")
  expect_match(report, "OK git version")
  expect_match(report, "ERROR codediff.nvim not found")
  expect_match(report, "clipboard provider: test") -- tests/minimal_init.lua's fake provider
end

T["should not ask for nui.nvim when the check runs"] = function()
  eq(run_check():find("nui", 1, true), nil)
end

T["should say the clipboard is off when export.clipboard is false"] = function()
  require("fathom.config").setup({ export = { clipboard = false } })
  local report = run_check()
  expect_match(report, "INFO export.clipboard is off")
  eq(report:find("clipboard provider", 1, true), nil)
end

T["functions_missing"] = MiniTest.new_set()

T["functions_missing"]["should name every function when the module cannot be loaded"] = function()
  eq(require("fathom.health").functions_missing("fathom.no_such_module", { "a", "b" }), { "a", "b" })
end

T["functions_missing"]["should name only what is not a function when the module loads"] = function()
  package.loaded["fathom.health_probe"] = { present = function() end, value = 1 }
  local missing = require("fathom.health").functions_missing("fathom.health_probe", { "present", "value", "absent" })
  package.loaded["fathom.health_probe"] = nil
  eq(missing, { "value", "absent" })
end

T["should mention the on_export callback when one is configured"] = function()
  require("fathom.config").setup({ export = { on_export = function() end } })
  expect_match(run_check(), "on_export callback configured")
end

T["should not mention sidekick.nvim when the check runs"] = function()
  eq(run_check():find("sidekick", 1, true), nil)
end

T["should register with :checkhealth when the plugin is on the runtimepath"] = function()
  vim.cmd("checkhealth fathom")
  -- rendering is async on newer Neovim; give it a moment
  vim.wait(3000, function()
    return #vim.api.nvim_buf_get_lines(0, 0, -1, false) > 5
  end, 50)
  local report = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.cmd("bwipeout!")
  expect_match(report, "fathom.nvim", true)
  expect_match(report, "codediff.nvim not found", true)
end

return T
