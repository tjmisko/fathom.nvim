-- :checkhealth fathom. The report is read through recorders put in place of
-- vim.health's functions, so it does not depend on how a Neovim version
-- draws the health buffer. The unit runner has no codediff.nvim.
local helpers = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = helpers.eq, helpers.expect_match, helpers.expect_no_match

local config = require("fathom.config")

local REPORTER_LEVELS = { start = "START", ok = "OK", warn = "WARNING", error = "ERROR", info = "INFO" }

---Run fathom's check with every reporter recording, and give the report as
---one "LEVEL message" line per call. health.lua picks its reporters when it
---loads, so it is loaded fresh inside the recording and dropped after.
---@return string
local function health_report()
  local recorded = {}
  local originals = {}
  for name, level in pairs(REPORTER_LEVELS) do
    local recorder = function(message)
      recorded[#recorded + 1] = level .. " " .. message
    end
    for _, field in ipairs({ name, "report_" .. name }) do
      originals[field] = vim.health[field]
      vim.health[field] = recorder
    end
  end
  package.loaded["fathom.health"] = nil
  local finished, failure = pcall(function()
    require("fathom.health").check()
  end)
  for field, original in pairs(originals) do
    vim.health[field] = original
  end
  package.loaded["fathom.health"] = nil
  assert(finished, failure)
  return table.concat(recorded, "\n")
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      config.setup()
      package.loaded["fathom.health_fixture"] = nil
    end,
  },
})

T["check"] = MiniTest.new_set()

T["check"]["should report Neovim, git and this repository as fine when run in the project"] = function()
  local report = health_report()
  expect_match(report, "^START fathom.nvim")
  expect_match(report, "\nOK Neovim %d+%.%d+%.%d+")
  expect_match(report, "\nOK git version ")
  expect_match(report, "OK git repository: " .. vim.fn.getcwd(), true)
end

T["check"]["should report an error naming codediff.nvim when codediff is not on the runtimepath"] = function()
  expect_match(health_report(), "\nERROR codediff.nvim not found")
end

T["check"]["should name the clipboard provider when exports go to the clipboard"] = function()
  -- tests/minimal_init.lua names its fake provider "test".
  expect_match(health_report(), "\nOK clipboard provider: test")
end

T["check"]["should report the clipboard as off and name no provider when export.clipboard is false"] = function()
  config.setup({ export = { clipboard = false } })
  local report = health_report()
  expect_match(report, "\nINFO export.clipboard is off")
  expect_no_match(report, "clipboard provider", true)
end

T["check"]["should mention the on_export callback when one is set"] = function()
  config.setup({ export = { on_export = function() end } })
  expect_match(health_report(), "\nINFO export.on_export callback configured")
end

T["check"]["should not mention the callback when on_export is not a function"] = function()
  config.setup({ export = { on_export = "not a function" } })
  expect_no_match(health_report(), "on_export", true)
end

T["check"]["should ask for no plugin fathom no longer uses when run"] = function()
  local report = health_report()
  expect_no_match(report, "nui", true)
  expect_no_match(report, "sidekick", true)
end

T["check"]["should be found by :checkhealth when fathom is on the runtimepath"] = function()
  vim.cmd("checkhealth fathom")
  -- Newer Neovims fill the health buffer after the command returns.
  vim.wait(3000, function()
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find("codediff.nvim not found", 1, true) ~= nil
  end, 25)
  local shown = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  vim.cmd("bwipeout!")
  expect_match(shown, "fathom.nvim", true)
  expect_match(shown, "codediff.nvim not found", true)
end

T["functions_missing"] = MiniTest.new_set()

T["functions_missing"]["should give every name when the module does not load"] = function()
  local health = require("fathom.health")
  eq(health.functions_missing("fathom.module_that_is_not_there", { "open", "close" }), { "open", "close" })
end

T["functions_missing"]["should give every name when the module is not a table"] = function()
  package.loaded["fathom.health_fixture"] = function() end
  eq(require("fathom.health").functions_missing("fathom.health_fixture", { "open" }), { "open" })
end

T["functions_missing"]["should give the names that are absent or not functions when the module loads"] = function()
  package.loaded["fathom.health_fixture"] = { open = function() end, close = "a string", count = 3 }
  local missing = require("fathom.health").functions_missing("fathom.health_fixture", { "open", "close", "count", "reset" })
  eq(missing, { "close", "count", "reset" })
end

T["functions_missing"]["should give nothing when no names are asked for"] = function()
  eq(require("fathom.health").functions_missing("fathom.module_that_is_not_there", {}), {})
end

return T
