local H = dofile("tests/helpers.lua")
local eq = H.eq

local focus = require("review.focus")
local config = require("review.config")

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      config.setup({})
    end,
  },
})

local function write(data)
  local path = vim.fn.tempname() .. ".json"
  vim.fn.writefile({ type(data) == "string" and data or vim.json.encode(data) }, path)
  return path
end

local function paths(files)
  return vim.tbl_map(function(file)
    return file.path
  end, files)
end

local SAMPLE = {
  core = {
    { path = "src/session.rs", intent = "Make a session survive its agent restarting." },
    { path = "src/agent.rs" },
  },
  peripheral = {
    { path = "docs/x.md", intent = "Explain the new restart behaviour." },
    { path = "vendor/**", intent = "Vendored update of X." },
  },
}

T["read"] = MiniTest.new_set()

T["read"]["should keep entries and intents when the file is valid"] = function()
  local result = focus.read(write(SAMPLE))
  eq(#result.core, 2)
  eq(result.core[1].intent, "Make a session survive its agent restarting.")
  eq(result.core[2].intent, nil)
  eq(result.peripheral[2].path, "vendor/**")
end

T["read"]["should return nil when the file is missing"] = function()
  eq(focus.read(vim.fn.tempname()), nil)
end

T["read"]["should return nil when the file is not JSON"] = function()
  eq(focus.read(write("## Review focus")), nil)
end

T["read"]["should return nil when both lists are empty"] = function()
  eq(focus.read(write({ core = {}, peripheral = {} })), nil)
end

T["read"]["should skip entries without a path when some are malformed"] = function()
  local result = focus.read(write({ core = { { intent = "no path" }, { path = "" }, "a.rs", { path = "b.rs", intent = vim.NIL } } }))
  eq(#result.core, 1)
  eq(result.core[1].path, "b.rs")
  eq(result.core[1].intent, nil)
  eq(result.peripheral, {})
end

T["entry_for"] = MiniTest.new_set()

T["entry_for"]["should rank core in listed order before peripheral when paths match"] = function()
  local f = focus.read(write(SAMPLE))
  eq(focus.entry_for(f, "src/session.rs"), { rank = 1, core = true, intent = "Make a session survive its agent restarting." })
  eq(focus.entry_for(f, "src/agent.rs").rank, 2)
  eq(focus.entry_for(f, "docs/x.md"), { rank = 3, core = false, intent = "Explain the new restart behaviour." })
end

T["entry_for"]["should match a double-star glob across directories"] = function()
  local f = focus.read(write(SAMPLE))
  eq(focus.entry_for(f, "vendor/x/lib/a.c").rank, 4)
  eq(focus.entry_for(f, "vendor/a.c").intent, "Vendored update of X.")
  eq(focus.entry_for(f, "src/vendor/a.c"), nil)
end

T["entry_for"]["should keep a single star within one directory when matching"] = function()
  local f = focus.read(write({ core = { { path = "src/*.rs" } } }))
  eq(focus.entry_for(f, "src/a.rs").rank, 1)
  eq(focus.entry_for(f, "src/sub/a.rs"), nil)
end

T["entry_for"]["should match everything below a directory when the path ends in a slash"] = function()
  local f = focus.read(write({ peripheral = { { path = "docs/" } } }))
  eq(focus.entry_for(f, "docs/a/b.md").rank, 1)
  eq(focus.entry_for(f, "docsx/a.md"), nil)
end

T["entry_for"]["should prefer an exact path over an earlier glob when both match"] = function()
  local f = focus.read(write({ core = { { path = "src/**", intent = "All of src." }, { path = "src/a.rs", intent = "This one." } } }))
  eq(focus.entry_for(f, "src/a.rs"), { rank = 2, core = true, intent = "This one." })
  eq(focus.entry_for(f, "src/b.rs").rank, 1)
end

T["entry_for"]["should take the first entry when a path is listed twice"] = function()
  local f = focus.read(write({ core = { { path = "a.rs", intent = "First." } }, peripheral = { { path = "a.rs", intent = "Again." } } }))
  eq(focus.entry_for(f, "a.rs"), { rank = 1, core = true, intent = "First." })
end

T["entry_for"]["should match literally when a path has spaces or brackets"] = function()
  local f = focus.read(write({ core = { { path = "my docs/read me.md" }, { path = "app/[id]/page.tsx" } } }))
  eq(focus.entry_for(f, "my docs/read me.md").rank, 1)
  eq(focus.entry_for(f, "app/[id]/page.tsx").rank, 2)
end

T["sort"] = MiniTest.new_set()

T["sort"]["should put core first, then peripheral, then the rest in their order"] = function()
  local f = focus.read(write(SAMPLE))
  local status = {
    unstaged = {
      { path = "README.md" },
      { path = "docs/x.md" },
      { path = "src/agent.rs" },
      { path = "Cargo.lock" },
      { path = "vendor/x/a.c" },
      { path = "src/session.rs" },
    },
    staged = {},
  }
  eq(focus.sort(f, status), true)
  eq(paths(status.unstaged), { "src/session.rs", "src/agent.rs", "docs/x.md", "vendor/x/a.c", "README.md", "Cargo.lock" })
  eq(focus.sort(f, status), false)
end

T["sort"]["should keep the diff order of files matched by one glob"] = function()
  local f = focus.read(write(SAMPLE))
  local status = { unstaged = { { path = "vendor/z.c" }, { path = "a.txt" }, { path = "vendor/a.c" } } }
  focus.sort(f, status)
  eq(paths(status.unstaged), { "vendor/z.c", "vendor/a.c", "a.txt" })
end

T["sort"]["should leave the order alone when no listed path is in the diff"] = function()
  local f = focus.read(write({ core = { { path = "gone.rs", intent = "Stale." } } }))
  local status = { unstaged = { { path = "b.rs" }, { path = "a.rs" } } }
  eq(focus.sort(f, status), false)
  eq(paths(status.unstaged), { "b.rs", "a.rs" })
end

T["sort"]["should order each group on its own when several have files"] = function()
  local f = focus.read(write({ core = { { path = "a.rs" } } }))
  local status = { unstaged = { { path = "b.rs" }, { path = "a.rs" } }, staged = { { path = "c.rs" }, { path = "a.rs" } } }
  focus.sort(f, status)
  eq(paths(status.unstaged), { "a.rs", "b.rs" })
  eq(paths(status.staged), { "a.rs", "c.rs" })
end

T["path"] = MiniTest.new_set()

T["path"]["should be nil when the option is off"] = function()
  vim.env.REVIEW_FOCUS_FILE = "/x/focus.json"
  config.setup({})
  eq(focus.path(), nil)
  vim.env.REVIEW_FOCUS_FILE = nil
end

T["path"]["should read the env var when enabled without a file"] = function()
  vim.env.REVIEW_FOCUS_FILE = "/x/focus.json"
  config.setup({ focus = { enabled = true } })
  eq(focus.path(), "/x/focus.json")
  vim.env.REVIEW_FOCUS_FILE = nil
end

T["path"]["should prefer the configured file when both are set"] = function()
  vim.env.REVIEW_FOCUS_FILE = "/x/focus.json"
  config.setup({ focus = { enabled = true, file = "/y/focus.json" } })
  eq(focus.path(), "/y/focus.json")
  vim.env.REVIEW_FOCUS_FILE = nil
end

return T
