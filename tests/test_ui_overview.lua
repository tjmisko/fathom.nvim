local H = dofile("tests/helpers.lua")
local eq, expect_match, expect_no_match = H.eq, H.expect_match, H.expect_no_match

local overview = require("fathom.ui.overview")
local frame = require("fathom.ui.frame")
local github = require("fathom.github")

local NOW = overview.iso_time("2026-12-10T12:00:00Z")

local function snapshot(overrides)
  local base = {
    id = "PR_18",
    url = "https://github.com/o/r/pull/18",
    viewer = "me",
    created_at = "2026-12-10T09:00:00Z",
    fetched_at = NOW - 240,
    head_oid = "a1b2c3d4e5f6",
    title = "Run the PR fetch in the background",
    body = "",
    state = "OPEN",
    author = "claude",
    base = "main",
    head = "feat/background-fetch",
    additions = 214,
    deletions = 87,
    changed_files = 9,
    checks = {
      { name = "a", state = "passed" },
      { name = "b", state = "passed" },
      { name = "c", state = "pending" },
    },
    reviews = {},
    threads = {},
    timeline = {},
    files = {},
  }
  return vim.tbl_extend("force", base, overrides or {})
end

local function view(overrides)
  local base = {
    number = 18,
    commit = "a1b2c3d4e5f6",
    snapshot = snapshot(),
    refreshing = false,
    posts = {},
    now = NOW,
  }
  return vim.tbl_extend("force", base, overrides or {})
end

local function text_of(canvas)
  return table.concat(canvas.lines, "\n")
end

local function width_max(canvas)
  local widest = 0
  for _, line in ipairs(canvas.lines) do
    widest = math.max(widest, frame.text_width(line))
  end
  return widest
end

local function row_of(canvas, needle)
  for index, line in ipairs(canvas.lines) do
    if line:find(needle, 1, true) then
      return index - 1
    end
  end
end

local T = MiniTest.new_set()

T["time"] = MiniTest.new_set()

T["time"]["should read an ISO 8601 UTC time as seconds since the epoch"] = function()
  eq(overview.iso_time("1970-01-01T00:00:00Z"), 0)
  eq(overview.iso_time("2000-03-01T00:00:01Z"), 951868801)
  eq(overview.iso_time("2024-02-29T23:59:59Z"), 1709251199)
end

T["time"]["should refuse what is not an ISO time"] = function()
  eq(overview.iso_time(nil), nil)
  eq(overview.iso_time(""), nil)
  eq(overview.iso_time(12), nil)
  eq(overview.iso_time("yesterday"), nil)
  eq(overview.iso_time("2026-13-01T00:00:00Z"), nil)
  eq(overview.iso_time("2026-12-10T25:00:00Z"), nil)
end

T["time"]["should say how long ago in the largest whole unit"] = function()
  eq(overview.ago(0), "just now")
  eq(overview.ago(59), "just now")
  eq(overview.ago(-30), "just now")
  eq(overview.ago(nil), "just now")
  eq(overview.ago(240), "4 min ago")
  eq(overview.ago(3600), "1 hour ago")
  eq(overview.ago(3 * 3600 + 5), "3 hours ago")
  eq(overview.ago(86400 * 2), "2 days ago")
  eq(overview.ago(86400 * 90), "3 months ago")
  eq(overview.ago(86400 * 365 * 3), "3 years ago")
end

T["markdown"] = MiniTest.new_set()

local function md(text, width)
  local canvas = frame.canvas_new()
  overview.markdown_render(canvas, text, 2, width or 40)
  return canvas
end

T["markdown"]["should drop heading marks, dot bullets and bar fenced code"] = function()
  local canvas = md("## Summary\n\n- one\n- two\n\n```sh\nmake test\n```\n1. first")
  eq(canvas.lines, { "  Summary", "", "  • one", "  • two", "", "  ▎ make test", "  1. first" })
end

T["markdown"]["should join a paragraph's lines and wrap it at the width"] = function()
  local canvas = md("one two three\nfour five six seven eight", 14)
  eq(canvas.lines, { "  one two three", "  four five six", "  seven eight" })
end

T["markdown"]["should hang a wrapped bullet under its text and nest by indent"] = function()
  local canvas = md("- alpha beta gamma delta\n  - inner", 14)
  eq(canvas.lines, { "  • alpha beta", "    gamma delta", "    • inner" })
end

T["markdown"]["should never wrap fenced code, only cut it"] = function()
  local canvas = md("```\n" .. string.rep("x", 60) .. "\n```", 20)
  eq(#canvas.lines, 1)
  eq(frame.text_width(canvas.lines[1]) <= 22, true)
  expect_match(canvas.lines[1], "…$")
end

T["markdown"]["should hand text rows to the inline markdown parser and keep code out of it"] = function()
  local canvas = md("Keyed by `headRefOid` now.\n\n```\nnot `inline`\n```")
  eq(#canvas.snippets, 1)
  eq(canvas.snippets[1].lang, "markdown_inline")
  eq(canvas.snippets[1].code, { "Keyed by `headRefOid` now." })
  eq(canvas.snippets[1].rows[1], { row = 0, col = 2, limit = 2 + #"Keyed by `headRefOid` now." })
end

T["markdown"]["should keep CRLF, tabs, quotes and an unclosed fence from breaking the layout"] = function()
  local canvas = md("> quoted\r\nplain\twith tab\r\n```\ncode")
  eq(canvas.lines, { "  │ quoted", "  plain with tab", "  ▎ code" })
end

T["markdown"]["should collapse runs of blank lines and draw nothing for empty text"] = function()
  eq(md("a\n\n\n\nb").lines, { "  a", "", "  b" })
  eq(md("").lines, {})
  eq(md("\n\n").lines, {})
end

T["tables"] = MiniTest.new_set()

T["tables"]["should align columns under a ruled header"] = function()
  eq(md("| PR | What |\n|---|---|\n| #353 | health |\n| #1 | x |").lines, {
    "  PR    What",
    "  ────  ──────",
    "  #353  health",
    "  #1    x",
  })
end

T["tables"]["should wrap a long cell inside its column and keep short columns whole"] = function()
  eq(md("| PR | What |\n|---|---|\n| #353 | one two three four five |\n| #1 | x |", 20).lines, {
    "  PR    What",
    "  ────  ──────────────",
    "  #353  one two three",
    "        four five",
    "  #1    x",
  })
end

T["tables"]["should follow the delimiter row's alignments"] = function()
  eq(md("a | b | c\n:-- | :-: | --:\nleft | mid | 1\nx | y | 1000").lines, {
    "  a      b      c",
    "  ────  ───  ────",
    "  left  mid     1",
    "  x      y   1000",
  })
end

T["tables"]["should split on every pipe but an escaped one"] = function()
  eq(md("| a | b |\n|---|---|\n| `x \\| y` | \\d |").lines, { "  a        b", "  ───────  ──", "  `x | y`  \\d" })
  eq(md("| a | b |\n|---|---|\n| `x | y` |").lines, { "  a   b", "  ──  ──", "  `x  y`" })
end

T["tables"]["should leave missing cells blank and drop extra ones"] = function()
  eq(md("| a | b |\n|---|---|\n| 1 |\n| 1 | 2 | 3 |\n| | 2 |").lines, { "  a  b", "  ─  ─", "  1", "  1  2", "     2" })
end

T["tables"]["should measure wide characters by the cells they take"] = function()
  eq(md("| a | b |\n|---|---|\n| 日本 | x |\n| y | z |").lines, { "  a     b", "  ────  ─", "  日本  x", "  y     z" })
end

T["tables"]["should list each row when there are too many columns for the width"] = function()
  local source = "| Name | Result | Detail |\n|---|---|---|\n| alpha service | passed at once | one two three four |\n| beta service | | all is well here |"
  eq(md(source, 24).lines, {
    "  Name: alpha service",
    "  Result: passed at once",
    "  Detail: one two three",
    "    four",
    "",
    "  Name: beta service",
    "  Detail: all is well",
    "    here",
  })
end

T["tables"]["should never draw past the width, nor lose a word"] = function()
  local source = "| Name | Result | Detail |\n|---|:-:|--:|\n| alpha日本語 | passed at once | one two three four five six |"
  for width = 10, 80 do
    local canvas = md(source, width)
    eq(width_max(canvas) <= width + 2, true)
    local text = text_of(canvas):gsub("%s", "")
    expect_match(text, "six")
  end
end

T["tables"]["should hand each cell to the inline parser where it was drawn"] = function()
  local canvas = md("| a | b |\n|---|---|\n| `日` | one two three four |\n\nafter `x`", 20)
  local snippet = canvas.snippets[1]
  eq(snippet.code, { "`日`", "one two three", "four", "after `x`" })
  for index, row in ipairs(snippet.rows) do
    eq(canvas.lines[row.row + 1]:sub(row.col + 1, row.limit), snippet.code[index])
  end
end

T["tables"]["should place the inline text of a listed row too"] = function()
  local canvas = md("| Name | Result | |\n|---|---|---|\n| alpha `service` | passed at once | no header for this one |", 20)
  local snippet = canvas.snippets[1]
  eq(#snippet.rows, #snippet.code)
  for index, row in ipairs(snippet.rows) do
    eq(canvas.lines[row.row + 1]:sub(row.col + 1, row.limit), snippet.code[index])
  end
end

T["tables"]["should stand apart from a paragraph above and end at the next block"] = function()
  eq(md("text\n| a |\n|---|\n| 1 |\n- item").lines, { "  text", "", "  a", "  ─", "  1", "  • item" })
  eq(md("| a |\n|---|\n| 1 |\n</details>").lines, { "  a", "  ─", "  1", "  </details>" })
  eq(md("| a |\n|---|\n| 1 |\n\nafter").lines, { "  a", "  ─", "  1", "", "  after" })
end

T["tables"]["should keep pipes without a matching delimiter row a paragraph"] = function()
  eq(md("a | b\nc | d").lines, { "  a | b c | d" })
  eq(md("| a | b |\n|---|").lines, { "  | a | b | |---|" })
  eq(md("a\n---").lines, { "  a ---" })
end

T["tables"]["should leave a table in fenced code as it is"] = function()
  eq(md("```\n| a |\n|---|\n```").lines, { "  ▎ | a |", "  ▎ |---|" })
end

T["tables"]["should draw a table with only a header"] = function()
  eq(md("| a | b |\n|---|---|").lines, { "  a  b", "  ─  ─" })
  eq(md("| alpha alpha alpha | beta beta beta |\n|---|---|", 20).lines, { "  alpha al…:", "  beta bet…:" })
end

T["tables"]["should use the whole box in the overview while text stays narrower"] = function()
  local long = vim.trim(string.rep("word ", 60))
  local view_table = view()
  view_table.snapshot = vim.tbl_extend("force", view_table.snapshot, { body = long .. "\n\n| a | b |\n|---|---|\n| 1 | " .. long .. " |" })
  local canvas = overview.render_body(view_table, 130, 0)
  local rule = canvas.lines[row_of(canvas, "─  ─") + 1]
  eq(frame.text_width(rule), 128)
  eq(frame.text_width(canvas.lines[3]) <= 2 + overview.TEXT_WIDTH, true)
end

T["header"] = MiniTest.new_set()

T["header"]["should show number, title, state, author, branches, commit and diffstat"] = function()
  local canvas = overview.render_header(view(), 130, 0)
  eq(#canvas.lines, 3)
  expect_match(canvas.lines[1], "^  #18 Run the PR fetch in the background%s+ open $")
  expect_match(canvas.lines[2], "@claude  main ← feat/background%-fetch  a1b2c3d")
  expect_match(canvas.lines[2], "%+214 −87  9 files$")
end

T["header"]["should count checks and name who requested changes or approved"] = function()
  local reviews = {
    { kind = "review", author = "octocat", state = "APPROVED" },
    { kind = "review", author = "octocat", state = "CHANGES_REQUESTED" },
    { kind = "review", author = "hubot", state = "COMMENTED" },
    { kind = "review", author = "mona", state = "APPROVED" },
    { kind = "review", author = "lisa", state = "CHANGES_REQUESTED" },
    { kind = "review", author = "lisa", state = "DISMISSED" },
  }
  local threads = { { resolved = false, comments = {} }, { resolved = true, comments = {} }, { resolved = false, comments = {} } }
  local canvas = overview.render_header(view({ snapshot = snapshot({ reviews = reviews, threads = threads }) }), 130, 0)
  local line = canvas.lines[3]
  expect_match(line, "✓ 2 passed   ● 1 running", true)
  expect_match(line, "@octocat requested changes   @mona approved", true)
  expect_no_match(line, "hubot")
  expect_no_match(line, "lisa")
  expect_match(line, "2 of 3 threads open", true)
end

T["header"]["should say there are no checks and leave out threads when there are none"] = function()
  local canvas = overview.render_header(view({ snapshot = snapshot({ checks = {}, threads = {} }) }), 130, 0)
  expect_match(canvas.lines[3], "no checks", true)
  expect_no_match(canvas.lines[3], "thread")
end

T["header"]["should show cached age with a spinner while refreshing"] = function()
  local canvas = overview.render_header(view({ refreshing = true }), 130, 3)
  expect_match(canvas.lines[3], "⠸ cached 4 min ago$")
end

T["header"]["should say updated just now after a refresh landed"] = function()
  local canvas = overview.render_header(view({ refreshed_at = NOW - 5 }), 130, 0)
  expect_match(canvas.lines[3], "updated just now$")
  canvas = overview.render_header(view({ refreshed_at = NOW - 600 }), 130, 0)
  expect_match(canvas.lines[3], "updated 10 min ago$")
end

T["header"]["should show the cache's age when no refresh ran here"] = function()
  local canvas = overview.render_header(view(), 130, 0)
  expect_match(canvas.lines[3], "cached 4 min ago$")
end

T["header"]["should show why the refresh failed on one line"] = function()
  local canvas = overview.render_header(view({ refresh_error = "gh api graphql failed:\nHTTP 502" }), 130, 0)
  expect_match(canvas.lines[3], "cached 4 min ago  ✗ gh api graphql failed: HTTP 502$")
end

T["header"]["should cope with no snapshot at all"] = function()
  local v = view({ title = "From the session" })
  v.snapshot = nil
  local canvas = overview.render_header(v, 130, 0)
  expect_match(canvas.lines[1], "#18 From the session")
  expect_match(canvas.lines[2], "a1b2c3d")
  expect_match(canvas.lines[3], "not read from GitHub yet$")
end

T["header"]["should keep every line within the width when the title and error are long"] = function()
  local long = view({
    snapshot = snapshot({ title = string.rep("Very long title ", 20), head = string.rep("branch/", 20) }),
    refresh_error = string.rep("error ", 50),
  })
  for _, width in ipairs({ 130, 80, 40 }) do
    local canvas = overview.render_header(long, width, 0)
    eq(width_max(canvas) <= width, true)
  end
end

T["body"] = MiniTest.new_set()

local TIMELINE = {
  { kind = "comment", id = "IC1", author = "octocat", created_at = "2026-12-10T10:00:00Z", body = "Does the cache survive a force-push?" },
  { kind = "review", id = "R1", author = "octocat", state = "CHANGES_REQUESTED", created_at = "2026-12-10T11:00:00Z", body = "Key the cache by head." },
  {
    kind = "push",
    author = "claude",
    created_at = "2026-12-10T11:20:00Z",
    commits = { { oid = "e4f5a6b7", headline = "fix: key the cache by head commit" }, { oid = "a1b2c3d4", headline = "test: force-push" } },
  },
}
local THREADS = {
  { id = "T1", resolved = false, comments = { { review_id = "R1" } } },
  { id = "T2", resolved = true, comments = { { review_id = "R1" }, { review_id = "R9" } } },
  { id = "T3", resolved = false, comments = { { review_id = "R2" } } },
}

T["body"]["should open with the description as @author opened, then the conversation oldest first"] = function()
  local canvas = overview.render_body(view({ snapshot = snapshot({ body = "## Summary\n\nOpening never waits.", timeline = TIMELINE, threads = THREADS }) }), 130, 0)
  local text = text_of(canvas)
  expect_match(canvas.lines[1], "^  @claude  opened%s+3 hours ago$")
  expect_match(text, "  Summary\n\n  Opening never waits.", true)
  local comment = row_of(canvas, "@octocat  commented")
  local review = row_of(canvas, "@octocat  requested changes  2 inline threads")
  local push = row_of(canvas, "@claude  pushed 2 commits")
  eq(comment < review and review < push, true)
  expect_match(canvas.lines[comment + 1], "2 hours ago$")
  expect_match(text, "  e4f5a6b  fix: key the cache by head commit", true)
  expect_match(canvas.lines[#canvas.lines], "c write a comment on the PR", true)
  eq(canvas.items, { 0, comment, review, push })
end

T["body"]["should wrap text at 96 columns in a wide window"] = function()
  local words = string.rep("word ", 60)
  local canvas = overview.render_body(view({ snapshot = snapshot({ body = words }) }), 130, 0)
  eq(width_max(canvas) <= 2 + 96 + 2, true)
  for _, line in ipairs(canvas.lines) do
    if line:find("word", 1, true) then
      eq(frame.text_width(line) <= 98, true)
    end
  end
end

T["body"]["should keep within a narrow window"] = function()
  local canvas = overview.render_body(view({ snapshot = snapshot({ body = string.rep("abc ", 40), timeline = TIMELINE, threads = THREADS }) }), 50, 0)
  eq(width_max(canvas) <= 50, true)
end

T["body"]["should say there is no description, or that GitHub was not read yet"] = function()
  expect_match(text_of(overview.render_body(view(), 130, 0)), "No description.", true)
  local v = view()
  v.snapshot = nil
  local canvas = overview.render_body(v, 130, 0)
  expect_match(text_of(canvas), "Not read from GitHub yet; R reads it.", true)
  expect_match(canvas.lines[1], "The description  opened")
end

T["body"]["should show a comment being posted with a spinner and posting"] = function()
  local posts = { { body = "On it.", status = "posting", created = NOW } }
  local canvas = overview.render_body(view({ posts = posts }), 130, 1)
  local row = row_of(canvas, "@me  commented")
  expect_match(canvas.lines[row + 1], "⠙ posting$")
  expect_match(text_of(canvas), "  On it.", true)
end

T["body"]["should show a failed comment with its reason and how to retry, keeping its text"] = function()
  local posts = { { body = "Keep me.", status = "failed", error = "HTTP 502\nBad Gateway", created = NOW } }
  local canvas = overview.render_body(view({ posts = posts }), 130, 0)
  local row = row_of(canvas, "@me  commented")
  expect_match(canvas.lines[row + 1], "✗ not posted: HTTP 502 Bad Gateway, c to retry$")
  expect_match(text_of(canvas), "  Keep me.", true)
end

T["body"]["should cut a long failure reason and still say c to retry"] = function()
  local posts = { { body = "x", status = "failed", error = string.rep("very bad ", 40), created = NOW } }
  local canvas = overview.render_body(view({ posts = posts }), 80, 0)
  local row = row_of(canvas, "@me  commented")
  expect_match(canvas.lines[row + 1], "…, c to retry$")
  eq(width_max(canvas) <= 80, true)
end

T["body"]["should settle a posted comment and drop it once the snapshot has it"] = function()
  local comment = { kind = "comment", id = "IC9", author = "me", body = "Done.", created_at = "2026-12-10T11:59:30Z" }
  local posts = { { body = "Done.", status = "posted", comment = comment, created = NOW } }
  local canvas = overview.render_body(view({ posts = posts }), 130, 0)
  local row = row_of(canvas, "@me  commented")
  expect_match(canvas.lines[row + 1], "just now$")
  local refreshed = view({ posts = posts, snapshot = snapshot({ timeline = { comment } }) })
  eq(#overview.entries(refreshed), 1)
end

T["body"]["should name an unknown viewer you"] = function()
  local posts = { { body = "hi", status = "posting", created = NOW } }
  local s = snapshot()
  s.viewer = nil
  local canvas = overview.render_body(view({ posts = posts, snapshot = s }), 130, 0)
  eq(row_of(canvas, "@you  commented") ~= nil, true)
end

T["body"]["should survive damaged timeline entries"] = function()
  local timeline = { "junk", { kind = "review" }, { kind = "push" }, { kind = "comment", body = 42 } }
  local canvas = overview.render_body(view({ snapshot = snapshot({ timeline = timeline }) }), 130, 0)
  expect_match(text_of(canvas), "@?  reviewed", true)
  expect_match(text_of(canvas), "Someone  pushed 0 commits", true)
end

T["standing"] = MiniTest.new_set()

T["standing"]["should keep each reviewer's latest decisive review and drop dismissed ones"] = function()
  eq(overview.review_standing({
    { author = "a", state = "CHANGES_REQUESTED" },
    { author = "b", state = "APPROVED" },
    { author = "a", state = "COMMENTED" },
    { author = "a", state = "APPROVED" },
    { author = "b", state = "DISMISSED" },
    { author = "", state = "APPROVED" },
    "junk",
  }), { { author = "a", state = "APPROVED" } })
  eq(overview.review_standing(nil), {})
end

-- Posting comments through a stubbed gh ------------------------------------------

local calls
local function runner_stub(respond)
  return function(cmd, _, on_exit)
    table.insert(calls, cmd)
    on_exit(respond(cmd))
    return {}
  end
end

local function ok_json(value)
  return { code = 0, stdout = vim.json.encode(value), stderr = "" }
end

local function variable(cmd, name)
  for i = 4, #cmd - 1 do
    if (cmd[i] == "-f" or cmd[i] == "-F") and cmd[i + 1]:sub(1, #name + 1) == name .. "=" then
      return cmd[i + 1]:sub(#name + 2)
    end
  end
end

local function posted(body)
  return ok_json({
    data = { addComment = { commentEdge = { node = { id = "IC_new", body = body, createdAt = "2026-12-10T12:00:00Z", author = { login = "me" }, url = "https://x/1" } } } },
  })
end

local function settle(fn)
  local settled = nil
  local post = fn(function(p)
    settled = p
  end)
  vim.wait(1000, function()
    return settled ~= nil
  end, 5)
  return post, settled
end

T["posting"] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      calls = {}
    end,
    post_case = function()
      github.runner_set(nil)
    end,
  },
})

T["posting"]["should show the comment as posting at once and settle it as posted"] = function()
  github.runner_set(runner_stub(function(cmd)
    return posted(variable(cmd, "body"))
  end))
  local session = { number = 18, snapshot = snapshot() }
  local post, settled = settle(function(on_settle)
    local p = overview.comment_submit(session, "  Looks right.\n", nil, on_settle)
    eq(p.status, "posting")
    eq(#session.comment_posts, 1)
    return p
  end)
  eq(settled, post)
  eq(post.status, "posted")
  eq(post.body, "Looks right.")
  eq(post.comment.id, "IC_new")
  eq(variable(calls[1], "subject"), "PR_18")
  expect_match(variable(calls[1], "query"), "addComment", true)
end

T["posting"]["should write a posted comment into the cached snapshot's timeline, and nothing for a refused one"] = function()
  local core_storage = require("fathom.core.storage")
  local cache = require("fathom.core.cache")
  local root = vim.fn.tempname()
  core_storage.roots_set(root .. "/data", root .. "/cache")
  local ok, err = pcall(function()
    assert(cache.cache_replace("o/r", 18, { head_oid = "abc", timeline = {} }, 1000))
    local fail = true
    github.runner_set(runner_stub(function(cmd)
      if fail then
        return { code = 1, stdout = "", stderr = "HTTP 502: Bad Gateway" }
      end
      return posted(variable(cmd, "body"))
    end))
    local session = { number = 18, repo = { slug = "o/r" }, snapshot = snapshot() }
    settle(function(on_settle)
      return overview.comment_submit(session, "Refused.", nil, on_settle)
    end)
    eq(assert(cache.cache_read("o/r", 18)).timeline, {})
    fail = false
    settle(function(on_settle)
      return overview.comment_submit(session, "Looks right.", overview.post_failed(session), on_settle)
    end)
    local read = assert(cache.cache_read("o/r", 18))
    eq(#read.timeline, 1)
    eq({ read.timeline[1].id, read.timeline[1].body, read.timeline[1].author }, { "IC_new", "Looks right.", "me" })
    eq(read.fetched_at, 1000)
    -- Shown once in the overview from a cache that has it and the post.
    local view = { snapshot = read, posts = session.comment_posts }
    eq(#overview.entries(view), 1)
  end)
  core_storage.roots_set(nil, nil)
  vim.fn.delete(root, "rf")
  if not ok then
    error(err, 0)
  end
end

T["posting"]["should keep the text and the reason when GitHub refuses, and retry in place"] = function()
  local fail = true
  github.runner_set(runner_stub(function(cmd)
    if fail then
      return { code = 1, stdout = "", stderr = "HTTP 502: Bad Gateway" }
    end
    return posted(variable(cmd, "body"))
  end))
  local session = { number = 18, snapshot = snapshot() }
  local post = settle(function(on_settle)
    return overview.comment_submit(session, "Keep me.", nil, on_settle)
  end)
  eq(post.status, "failed")
  eq(post.body, "Keep me.")
  expect_match(post.error, "HTTP 502", true)
  eq(overview.post_failed(session), post)

  fail = false
  local again = settle(function(on_settle)
    return overview.comment_submit(session, "Keep me, edited.", overview.post_failed(session), on_settle)
  end)
  eq(again, post)
  eq(#session.comment_posts, 1)
  eq(post.status, "posted")
  eq(post.error, nil)
  eq(post.body, "Keep me, edited.")
  eq(overview.post_failed(session), nil)
end

T["posting"]["should fail without a request when the PR's id is not known"] = function()
  github.runner_set(runner_stub(function()
    error("no request expected")
  end))
  local session = { number = 18, snapshot = nil }
  local post = settle(function(on_settle)
    return overview.comment_submit(session, "hello", nil, on_settle)
  end)
  eq(post.status, "failed")
  expect_match(post.error, "id is not known", true)
  eq(#calls, 0)
end

T["posting"]["should send nothing for empty text, and drop a failed comment emptied on retry"] = function()
  github.runner_set(runner_stub(function()
    error("no request expected")
  end))
  local session = { number = 18, snapshot = snapshot() }
  eq(overview.comment_submit(session, "  \n ", nil), nil)
  eq(session.comment_posts, {})
  local failed = { body = "old", status = "failed", error = "x", created = NOW }
  session.comment_posts = { failed }
  eq(overview.comment_submit(session, "", failed), nil)
  eq(session.comment_posts, {})
  eq(#calls, 0)
end

T["posting"]["should start a new comment when the retry target is not a failed one"] = function()
  github.runner_set(runner_stub(function(cmd)
    return posted(variable(cmd, "body"))
  end))
  local done = { body = "old", status = "posted", created = NOW }
  local session = { number = 18, snapshot = snapshot(), comment_posts = { done } }
  local post = settle(function(on_settle)
    return overview.comment_submit(session, "new", done, on_settle)
  end)
  eq(#session.comment_posts, 2)
  eq(done.body, "old")
  eq(post.body, "new")
end

T["url"] = MiniTest.new_set()

T["url"]["should open the PR's url from the snapshot, or build one from the slug"] = function()
  eq(overview.url_of({ number = 18, repo = { slug = "o/r" }, snapshot = snapshot({ url = "https://ghe.example/o/r/pull/18" }) }), "https://ghe.example/o/r/pull/18")
  eq(overview.url_of({ number = 18, repo = { slug = "o/r" } }), "https://github.com/o/r/pull/18")
end

T["view"] = MiniTest.new_set()

T["view"]["should read the session's snapshot, refresh state and posts"] = function()
  local s = snapshot()
  local v = overview.view_of({ number = 7, title = "t", pr_oid = "abc", snapshot = s, refresh_running = true, refresh_error = "e", refreshed_at = 5 }, 10)
  eq(v, { number = 7, title = "t", commit = "abc", snapshot = s, refreshing = true, refresh_error = "e", refreshed_at = 5, posts = {}, now = 10 })
end

T["comment_post"] = MiniTest.new_set()

T["comment_post"]["should post to the server the pull request is on"] = function()
  local github = require("fathom.github")
  local commands = {}
  github.runner_set(function(cmd, _, on_exit)
    table.insert(commands, table.concat(cmd, " "))
    on_exit({ code = 1, stdout = "", stderr = "offline" })
  end)
  for _, slug in ipairs({ "ghe.corp.example:o/r", "o/r" }) do
    overview.comment_submit({ repo = { slug = slug }, snapshot = { id = "PR_" .. slug }, comment_posts = {} }, "hi")
  end
  github.runner_set(nil)
  expect_match(commands[1], "--hostname ghe.corp.example", true)
  expect_no_match(commands[2], "--hostname", true)
end

T["hostile markdown"] = MiniTest.new_set()

T["hostile markdown"]["should render a heading with a long run of spaces in it at once"] = function()
  local started = vim.uv.hrtime()
  local canvas = md("# a" .. string.rep(" ", 20000) .. "b\n# " .. string.rep(" #", 10000) .. "x")
  eq(#canvas.lines, 3)
  -- It took minutes; this is no more than "not that".
  eq((vim.uv.hrtime() - started) / 1e9 < 5, true)
end

T["hostile markdown"]["should drop a heading's closing marks and keep a # that belongs to the text"] = function()
  eq(md("## Summary ##  \n### About C#\n# #").lines, { "  Summary", "", "  About C#", "", "  " })
end

T["hostile markdown"]["should close a fence only with the marks that opened it"] = function()
  eq(md("```\n~~~\n```\n- after").lines, { "  ▎ ~~~", "  • after" })
  eq(md("````md\n```lua\nx\n```\n````\n- after").lines, { "  ▎ ```lua", "  ▎ x", "  ▎ ```", "  • after" })
  eq(md("~~~\n~~~ not the end\n~~~~\n- after").lines, { "  ▎ ~~~ not the end", "  • after" })
end

T["hostile markdown"]["should not open a fence with code in a line that starts with three backticks"] = function()
  eq(md("```x``` is code\n\n- after").lines, { "  ```x``` is code", "", "  • after" })
end

T["hostile markdown"]["should draw huge and malformed tables at once"] = function()
  local started = vim.uv.hrtime()
  local columns = 3000
  md(string.rep("| a ", columns) .. "|\n" .. string.rep("|-", columns) .. "|\n" .. string.rep("| 1 |\n", 3000))
  md("| a | b |\n|---|---|\n| " .. string.rep("\\", 30000) .. " | " .. string.rep(" ", 30000) .. "x |")
  md("| a | b |\n|" .. string.rep("-", 30000) .. "x|---|")
  md(string.rep("| a | b |\n", 5000))
  eq((vim.uv.hrtime() - started) / 1e9 < 5, true)
end

T["hostile markdown"]["should leave out NUL bytes"] = function()
  eq(md("a\0b").lines, { "  ab" })
end

return T
