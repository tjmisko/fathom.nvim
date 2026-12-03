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

T["current"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      focus.set(nil)
    end,
  },
})

local SET = { core = { { path = "a.rs", intent = "Set." } } }

T["current"]["should be nil when the option is off"] = function()
  focus.set(SET)
  config.setup({})
  eq(focus.current(), nil)
end

T["current"]["should use the focus set for the review when enabled without a file"] = function()
  focus.set(SET)
  config.setup({ focus = { enabled = true } })
  eq(focus.current().core[1].intent, "Set.")
end

T["current"]["should prefer the configured file when both are set"] = function()
  local file = vim.fn.tempname()
  vim.fn.writefile({ vim.json.encode({ core = { { path = "b.rs", intent = "File." } } }) }, file)
  focus.set(SET)
  config.setup({ focus = { enabled = true, file = file } })
  eq(focus.current().core[1].intent, "File.")
  os.remove(file)
end

T["current"]["should be nil when nothing is set"] = function()
  config.setup({ focus = { enabled = true } })
  eq(focus.current(), nil)
end

T["parse_body"] = MiniTest.new_set()

local function parse(lines)
  return focus.parse_body(table.concat(lines, "\n"))
end

T["parse_body"]["should return nil when the body has no review focus section"] = function()
  eq(parse({ "## Summary", "- `a.txt` — Not a focus list." }), nil)
end

T["parse_body"]["should return nil when the section lists no files"] = function()
  eq(parse({ "## Review focus", "<!-- Core first. -->", "### Core", "### Peripheral", "## Testing" }), nil)
end

T["parse_body"]["should return nil when the body is nil or empty"] = function()
  eq(focus.parse_body(nil), nil)
  eq(focus.parse_body(""), nil)
end

T["parse_body"]["should ignore bullets inside html comments when parsing the section"] = function()
  eq(
    parse({ "## Review focus", "<!--", "### Core", "- `example.rs` — From the template.", "-->", "### Core", "- `a.rs` — Real. <!-- inline -->", "<!-- - `b.rs` — Hidden. -->" }),
    { core = { { path = "a.rs", intent = "Real." } }, peripheral = {} }
  )
end

T["parse_body"]["should keep core order and split peripheral when both are listed"] = function()
  eq(parse({ "## Review focus", "### Core", "- `z.rs` — Last by name.", "- `a.rs` — First by name.", "### Peripheral", "- `docs/x.md` — Docs." }), {
    core = { { path = "z.rs", intent = "Last by name." }, { path = "a.rs", intent = "First by name." } },
    peripheral = { { path = "docs/x.md", intent = "Docs." } },
  })
end

T["parse_body"]["should accept each separator when a bullet has an intent"] = function()
  local f = parse({ "## Review focus", "### Core", "- `a` — Em dash.", "- `b` - Hyphen.", "- `c` -- Two hyphens.", "- `d` – En dash.", "- `e`: Colon." })
  eq(vim.tbl_map(function(e) return e.intent end, f.core), { "Em dash.", "Hyphen.", "Two hyphens.", "En dash.", "Colon." })
end

T["parse_body"]["should omit the intent when a bullet has none"] = function()
  eq(parse({ "## Review focus", "### Core", "- `a.rs`", "- `b.rs` — " }).core, { { path = "a.rs" }, { path = "b.rs" } })
end

T["parse_body"]["should keep spaces and globs in paths when parsing bullets"] = function()
  local f = parse({ "## Review focus", "### Peripheral", "- `my docs/read me.md` — Spaces.", "- `vendor/**` — Vendored.", "- `./src/*.rs`" })
  eq(vim.tbl_map(function(e) return e.path end, f.peripheral), { "my docs/read me.md", "vendor/**", "src/*.rs" })
end

T["parse_body"]["should keep the first entry when a path is listed twice"] = function()
  eq(parse({ "## Review focus", "### Core", "- `a.rs` — First.", "### Peripheral", "- `a.rs` — Again.", "- `b.rs`" }), {
    core = { { path = "a.rs", intent = "First." } },
    peripheral = { { path = "b.rs" } },
  })
end

T["parse_body"]["should stop at the next section when parsing the focus"] = function()
  eq(parse({ "## Review focus", "### Core", "- `a.rs`", "## Testing", "- `b.rs` — Not focus.", "### Core", "- `c.rs`" }).core, { { path = "a.rs" } })
end

T["parse_body"]["should skip other subsections and plain bullets when parsing the focus"] = function()
  eq(
    parse({ "## Review focus", "- `top.rs` — No subsection.", "### Notes", "- `n.rs`", "### Core", "- plain text", "* `a.rs` — Star bullet." }),
    { core = { { path = "a.rs", intent = "Star bullet." } }, peripheral = {} }
  )
end

T["parse_body"]["should parse the section when the body has crlf line endings"] = function()
  eq(focus.parse_body("## Review focus\r\n### Core\r\n- `a.rs` — Windows.\r\n"), { core = { { path = "a.rs", intent = "Windows." } }, peripheral = {} })
end

T["parse_body"]["should match the heading in any case and with trailing spaces"] = function()
  eq(parse({ "## REVIEW Focus  ", "### CORE", "+ `a.rs`" }).core, { { path = "a.rs" } })
end

T["parse_body"]["should treat a lone backtick or unclosed path as a plain line"] = function()
  eq(parse({ "## Review focus", "### Core", "- `unclosed.rs — Oops.", "- `` — Empty." }), nil)
end

return T
