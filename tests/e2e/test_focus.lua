-- The PR's review focus: Core files first in the panel, then Peripheral, then
-- the rest, each row with its intent and the open file's intent pinned above.
local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match
local expect = MiniTest.expect
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

local sandbox = E.sandbox()

local LINES = 40 -- must match E.restart

-- git lists these by name: README.md, docs/x.md, src/agent.rs, src/session.rs, vendor/lib/a.c
local FILES = { "README.md", "docs/x.md", "src/agent.rs", "src/session.rs", "vendor/lib/a.c" }

local FOCUS = {
  core = {
    { path = "src/session.rs", intent = "Make a session survive its agent restarting." },
    { path = "src/agent.rs" },
    { path = "src/gone.rs", intent = "Not in this diff." },
  },
  peripheral = {
    { path = "docs/x.md", intent = "Explain the new restart behaviour." },
    { path = "vendor/**", intent = "Vendored update of X." },
  },
}

local function make_repo()
  local dir = E.tempdir()
  for _, name in ipairs(FILES) do
    vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. name), "p")
    vim.fn.writefile({ "one", "two", "three" }, dir .. "/" .. name)
  end
  E.git(dir, "init", "-q", "--initial-branch=main")
  E.git(dir, "add", ".")
  E.git(dir, "commit", "-q", "-m", "init")
  for _, name in ipairs(FILES) do
    vim.fn.writefile({ "one", "changed", "three" }, dir .. "/" .. name)
  end
  return dir
end

local repo, focus_file

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      vim.fn.delete(sandbox .. "/data/nvim/fathom", "rf")
      repo = make_repo()
      focus_file = vim.fn.tempname() .. ".json"
      vim.fn.writefile({ vim.json.encode(FOCUS) }, focus_file)
      E.restart(repo)
      -- A full-width panel, as in a typical setup for this
      child.lua([[require("codediff.config").options.explorer.position = "bottom"
        require("codediff.config").options.explorer.height = 8]])
    end,
    post_case = function()
      vim.fn.delete(repo, "rf")
      vim.fn.delete(focus_file)
    end,
    post_once = function()
      child.stop()
      vim.fn.delete(sandbox, "rf")
    end,
  },
})

local function enable_focus(file)
  child.lua(string.format([[require("fathom.config").get().focus = { enabled = true, file = %q }]], file or focus_file))
end

---Paths of the explorer's file rows, top to bottom.
local function panel_order()
  local order = {}
  for _, line in ipairs(vim.split(child.lua_get(E.EXPLORER_TEXT), "\n")) do
    for _, name in ipairs(FILES) do
      local file, dir = name:match("([^/]+)$"), name:match("^(.*)/") or ""
      if line:find(file, 1, true) and line:find(dir, 1, true) then
        table.insert(order, name)
      end
    end
  end
  return order
end

local function row(name)
  for _, line in ipairs(vim.split(child.lua_get(E.EXPLORER_TEXT), "\n")) do
    if line:find(name, 1, true) then
      return line
    end
  end
  return ""
end

local function winbar_text()
  return child.lua_get([[(function()
    local e = require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage())
    return vim.api.nvim_eval_statusline(vim.wo[e.winid].winbar, { winid = e.winid, use_winbar = true }).str
  end)()]])
end

local IN_FOCUS_ORDER = { "src/session.rs", "src/agent.rs", "docs/x.md", "vendor/lib/a.c", "README.md" }

T["should list core files first, then peripheral, then the rest when focus is enabled"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  eq(panel_order(), IN_FOCUS_ORDER)
end

T["should keep codediff's order when focus is off"] = function()
  child.cmd("Fathom open")
  E.wait_ready("README.md")
  eq(panel_order(), FILES)
  expect_match(row("session.rs"), "^  ")
end

T["should keep codediff's order when the focus file is missing"] = function()
  enable_focus(vim.fn.tempname())
  child.cmd("Fathom open")
  E.wait_ready("README.md")
  eq(panel_order(), FILES)
end

T["should walk files in focus order when moving with ]f"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  for i = 2, #IN_FOCUS_ORDER do
    child.type_keys("]f")
    E.wait_ready(IN_FOCUS_ORDER[i])
  end
  child.type_keys("]f") -- wraps around
  E.wait_ready("src/session.rs")
end

T["should leave a markdown file's filetype and ftplugin alone when codediff has the next path but not yet its buffer"] = function()
  child.cmd("Fathom open")
  E.wait_ready("README.md")
  vim.uv.sleep(300) -- the deferred setup of the first file
  -- Undoing markdown's ftplugin unmaps keys twice: E31, though silent.
  local seen = child.lua([[
    local lifecycle = require("codediff.ui.lifecycle")
    local get_paths = lifecycle.get_paths
    lifecycle.get_paths = function() return "src/session.rs", "src/session.rs" end
    vim.v.errmsg = ""
    require("fathom.diff_tab").file_changed(vim.api.nvim_get_current_tabpage())
    lifecycle.get_paths = get_paths
    return { vim.bo.filetype, vim.v.errmsg }
  ]])
  eq(seen, { "markdown", "" })
end

T["should skip to the next unreviewed file in focus order when marking"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  child.type_keys("\\vr")
  E.wait_ready("src/agent.rs")
  child.type_keys("\\vr")
  E.wait_ready("docs/x.md")
end

T["should mark core rows and show intents when focus is enabled"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  expect_match(row("session.rs"), "^▎ .*session%.rs src/  Make a session survive its agent restarting%.")
  expect_match(row("agent.rs"), "^▎ .*agent%.rs src/ ")
  expect_match(row("x.md"), "^  .*x%.md docs/  Explain the new restart behaviour%.")
  expect_match(row("a.c"), "Vendored update of X%.")
  expect_match(row("README.md"), "^  .*README%.md ")
end

T["should pin the open file's intent in the panel winbar when it has one"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  E.wait_for([[vim.wo[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid].winbar:find("Core", 1, true) ~= nil]], "intent in winbar")
  expect_match(winbar_text(), "│ Core Make a session survive its agent restarting%. +0/5   $")

  child.type_keys("]f")
  E.wait_ready("src/agent.rs")
  E.wait_for([[vim.wo[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid].winbar:find("Core", 1, true) == nil]], "no intent for agent.rs")

  child.type_keys("]f")
  E.wait_ready("docs/x.md")
  E.wait_for([[vim.wo[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid].winbar:find("Peripheral", 1, true) ~= nil]], "peripheral intent")
  expect_match(winbar_text(), "│ Peripheral Explain the new restart behaviour%.")
end

T["should cut the intents with an ellipsis when the panel is narrow"] = function()
  child.lua([[require("codediff.config").options.explorer.position = "left"
    require("codediff.config").options.explorer.width = 40]])
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  E.wait_for([[vim.wo[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid].winbar:find("Core", 1, true) ~= nil]], "intent in winbar")
  expect_match(row("session.rs"), "^▎ .*session%.rs src/  Make a ses…")
  expect_match(winbar_text(), "│ Core Make a %a+… 0/5   $")
end

T["should keep the focus order when codediff refreshes the file list"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  vim.fn.writefile({ "new" }, repo .. "/AAA.txt")
  child.lua([[_G.refreshed = false
    require("codediff.ui.refresh").request(vim.api.nvim_get_current_tabpage(), { full = true }, function() _G.refreshed = true end)]])
  E.wait_for([[_G.refreshed]], "refresh")
  E.wait_for(string.format([[(%s):find("AAA.txt", 1, true) ~= nil]], E.EXPLORER_TEXT), "new file listed")
  eq(panel_order(), IN_FOCUS_ORDER)
  local text = child.lua_get(E.EXPLORER_TEXT)
  expect_match(text, "README%.md.*AAA%.txt")
end

T["should not rebuild the panel when a refresh finds the same files"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  local FIRST_NODE = [[require("codediff.ui.explorer.tree").get_all_files(require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).tree)[1].node:get_id()]]
  local before = child.lua_get(FIRST_NODE)
  child.lua([[_G.refreshed = false
    require("codediff.ui.refresh").request(vim.api.nvim_get_current_tabpage(), { full = true }, function() _G.refreshed = true end)]])
  E.wait_for([[_G.refreshed]], "refresh")
  eq(child.lua_get(FIRST_NODE), before)
  eq(panel_order(), IN_FOCUS_ORDER)
end

T["should show the focus in the panel when a review opens"] = function()
  enable_focus()
  child.cmd("Fathom open")
  E.wait_ready("src/session.rs")
  E.wait_for([[vim.wo[require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid].winbar:find("Core", 1, true) ~= nil]], "intent in winbar")
  expect.reference_screenshot(child.get_screenshot(), nil, {
    directory = "tests/e2e/screenshots",
    ignore_text = { 1, LINES },
    ignore_attr = true,
  })
end

return T
