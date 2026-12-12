-- Runs one suite in this Neovim; the Makefile starts it as
--   nvim --headless --noplugin -u tests/minimal_init.lua -c "luafile tests/run.lua"
-- FATHOM_SUITE names the suite (unit, e2e, live, all), FATHOM_FILE one file.

local SUITE_GLOBS = {
  unit = { "tests/test_*.lua" },
  e2e = { "tests/e2e/test_*.lua" },
  live = { "tests/live/test_*.lua" },
  -- Everything that stays on this machine: live writes to GitHub.
  all = { "tests/test_*.lua", "tests/e2e/test_*.lua" },
}

---@param suite string
---@return string[]
local function suite_files(suite)
  local globs = SUITE_GLOBS[suite]
  if not globs then
    io.stderr:write("tests/run.lua: no suite named " .. suite .. "\n")
    vim.cmd("cquit 2")
    return {}
  end
  local files = {}
  for _, glob in ipairs(globs) do
    vim.list_extend(files, vim.fn.glob(glob, true, true))
  end
  return files
end

local file = vim.env.FATHOM_FILE
if file and file ~= "" then
  MiniTest.run_file(file)
  return
end

local suite = vim.env.FATHOM_SUITE or "unit"
MiniTest.run({
  collect = {
    find_files = function()
      return suite_files(suite)
    end,
  },
})
