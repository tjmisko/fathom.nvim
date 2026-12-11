-- Prototype of the PR overview: a large window over the diff with a pinned
-- header (what the PR is and where it stands) and a scrolling body (the
-- description, then the conversation). Mock data, self-contained:
--   proto/run pr
local M = {}

local ns = vim.api.nvim_create_namespace("fathom_proto_pr")
local PAD = 2
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

-- Mock PR ---------------------------------------------------------------------

local pr = {
  number = 18,
  title = "Run the PR fetch in the background",
  state = "open",
  author = "claude",
  base = "main",
  head = "feat/background-fetch",
  commit = "a1b2c3d",
  additions = 214,
  deletions = 87,
  files = 9,
  checks = { passed = 3, failed = 0, pending = 1 },
  cached_ago = "4 min ago",
  opened_ago = "3 hours ago",
  body = [[
## Summary

Opening a PR no longer waits on GitHub. The diff draws from the local
worktree and the cache; the title, body and threads refresh in the
background with one GraphQL query.

- `gh pr view` moves off the open path
- the two fetches become one, with both refspecs
- worktrees stay after a review, so reopening is instant

## Review focus

1. `lua/fathom/pr.lua`: the open path, `open_pr` down to `open_review_tab`
2. `lua/fathom/cache.lua`: new; what is cached and when it is trusted

## Testing

```sh
make test
```

The e2e suite gains `test_cache.lua`, which opens a PR with gh stubbed to
hang and checks that the diff still draws.]],
  timeline = {
    {
      kind = "comment",
      author = "octocat",
      ago = "2 hours ago",
      body = "Does the cache survive a force-push? The head ref changes but the PR number doesn't.",
    },
    {
      kind = "review",
      state = "changes",
      author = "octocat",
      ago = "1 hour ago",
      threads = 3,
      body = "The cache keying needs to include the head commit. Left three comments inline.",
    },
    {
      kind = "push",
      author = "claude",
      ago = "40 minutes ago",
      commits = { { "e4f5a6b", "fix: key the cache by head commit" }, { "a1b2c3d", "test: force-push invalidates the cache" } },
    },
    {
      kind = "comment",
      author = "claude",
      ago = "38 minutes ago",
      body = "Keyed by `headRefOid` now, and a force-push test covers it. The three threads are answered inline.",
    },
  },
}

-- Highlights ------------------------------------------------------------------

local function hl_get(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

local function setup_highlights()
  local function fg_of(name, from, extra)
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", { fg = hl_get(from).fg }, extra or {}))
  end
  local bg = hl_get("NormalFloat").bg or hl_get("Normal").bg or 0x1e1e2e
  fg_of("FathomMuted", "Comment")
  fg_of("FathomFaint", "NonText")
  fg_of("FathomKey", "Special")
  fg_of("FathomTitle", "Title", { bold = true })
  fg_of("FathomAuthor", "Function", { bold = true })
  fg_of("FathomOk", "DiagnosticOk")
  fg_of("FathomError", "DiagnosticError")
  fg_of("FathomBusy", "DiagnosticWarn")
  fg_of("FathomAdd", "Added")
  fg_of("FathomDel", "Removed")
  fg_of("FathomHash", "Special")
  fg_of("FathomHeading", "Title", { bold = true })
  fg_of("FathomCode", "String")
  vim.api.nvim_set_hl(0, "FathomStateOpen", { fg = bg, bg = hl_get("DiagnosticOk").fg, bold = true })
  vim.api.nvim_set_hl(0, "FathomStateChanges", { fg = hl_get("DiagnosticError").fg, bold = true })
  vim.api.nvim_set_hl(0, "FathomRule", { link = "FloatBorder" })
end

-- Canvas (same shape as the finish screen) ------------------------------------

local function new_canvas()
  local c = { lines = {}, spans = {} }
  function c.line(chunks)
    local text = ""
    local row = #c.lines
    for _, chunk in ipairs(chunks or {}) do
      if chunk[2] then
        table.insert(c.spans, { row, #text, #text + #chunk[1], chunk[2] })
      end
      text = text .. chunk[1]
    end
    table.insert(c.lines, text)
    return row
  end
  return c
end

local function spaces(n)
  return string.rep(" ", math.max(n, 0))
end

local function width_of(s)
  return vim.fn.strdisplaywidth(s)
end

---A line with chunks on the left and chunks pushed to the right edge.
local function split_line(c, width, left, right)
  local used = 0
  for _, ch in ipairs(left) do
    used = used + width_of(ch[1])
  end
  for _, ch in ipairs(right) do
    used = used + width_of(ch[1])
  end
  local chunks = vim.list_extend({}, left)
  table.insert(chunks, { spaces(width - used - PAD), nil })
  vim.list_extend(chunks, right)
  return c.line(chunks)
end

local function wrap(text, width)
  local out, current = {}, ""
  for word in text:gmatch("%S+") do
    if current == "" then
      current = word
    elseif width_of(current .. " " .. word) <= width then
      current = current .. " " .. word
    else
      table.insert(out, current)
      current = word
    end
  end
  if current ~= "" then
    table.insert(out, current)
  end
  return out
end

-- Header ------------------------------------------------------------------------

local state

local function render_header(width)
  local c = new_canvas()
  local pad = { spaces(PAD), nil }

  split_line(c, width,
    { pad, { "#" .. pr.number, "FathomMuted" }, { " ", nil }, { pr.title, "FathomTitle" } },
    { { " " .. pr.state .. " ", "FathomStateOpen" } })

  split_line(c, width, {
    pad,
    { "@" .. pr.author, "FathomAuthor" },
    { "  " .. pr.base, "FathomMuted" },
    { " ← ", "FathomFaint" },
    { pr.head, "FathomMuted" },
    { "  ", nil },
    { pr.commit, "FathomHash" },
  }, {
    { "+" .. pr.additions, "FathomAdd" },
    { " ", nil },
    { "−" .. pr.deletions, "FathomDel" },
    { "  " .. pr.files .. " files", "FathomMuted" },
  })

  local checks = pr.checks
  local left = { pad, { "✓ ", "FathomOk" }, { checks.passed .. " passed", nil } }
  if checks.pending > 0 then
    vim.list_extend(left, { { "   ", nil }, { "● ", "FathomBusy" }, { checks.pending .. " running", nil } })
  end
  vim.list_extend(left, {
    { "   ", nil },
    { "@octocat", "FathomAuthor" },
    { " requested changes", "FathomStateChanges" },
    { "   2 of 3 threads open", "FathomMuted" },
  })
  local status
  if state.refreshing then
    status = { { SPINNER[state.frame % #SPINNER + 1] .. " ", "FathomBusy" }, { "cached " .. pr.cached_ago, "FathomMuted" } }
  else
    status = { { "updated just now", "FathomMuted" } }
  end
  split_line(c, width, left, status)
  return c
end

-- Body --------------------------------------------------------------------------

local KIND_VERB = {
  comment = { "commented", "FathomMuted" },
  push = { "pushed", "FathomMuted" },
}

local function render_body(width)
  local c = new_canvas()
  c.items = {}
  local text_width = math.min(width - PAD * 2, 96)
  local indent = spaces(PAD)
  local md_rows = {}

  -- The description reads as the first entry: who opened it, then the text.
  c.items[#c.items + 1] = split_line(c, PAD * 2 + text_width,
    { { indent, nil }, { "@" .. pr.author, "FathomAuthor" }, { "  opened", "FathomMuted" } },
    { { pr.opened_ago, "FathomMuted" } })
  c.line()
  -- Light markdown: headings lose their #s and turn bold, bullets become
  -- dots, fenced code is indented behind a bar. Inline code comes from the
  -- markdown treesitter highlights.
  local in_fence = false
  for _, line in ipairs(vim.split(pr.body, "\n")) do
    local level, heading = line:match("^(#+)%s+(.*)$")
    if line:match("^```") then
      in_fence = not in_fence
    elseif in_fence then
      c.line({ { indent, nil }, { "▎ ", "FathomFaint" }, { line, "FathomCode" } })
    elseif heading then
      c.line({ { indent, nil }, { heading, level == "#" and "FathomTitle" or "FathomHeading" } })
    elseif line:match("^%- ") then
      md_rows[#md_rows + 1] = c.line({ { indent, nil }, { "•", "FathomFaint" }, { line:sub(2), nil } })
    else
      md_rows[#md_rows + 1] = c.line({ { indent .. line, nil } })
    end
  end

  for _, event in ipairs(pr.timeline) do
    c.line()
    c.line({ { indent .. string.rep("─", text_width), "FathomRule" } })
    local verb = KIND_VERB[event.kind]
    if event.kind == "review" then
      verb = { "requested changes", "FathomStateChanges" }
    end
    local right = { { event.ago, "FathomMuted" } }
    if event.status == "posting" then
      right = { { SPINNER[state.frame % #SPINNER + 1] .. " ", "FathomBusy" }, { "posting", "FathomMuted" } }
    elseif event.status == "failed" then
      right = { { "✗ not posted: " .. event.error .. ", c to retry", "FathomError" } }
    end
    local left = { { indent, nil }, { "@" .. event.author, "FathomAuthor" }, { "  ", nil }, verb }
    if event.threads then
      vim.list_extend(left, { { "  " .. event.threads .. " inline threads", "FathomMuted" } })
    end
    c.items[#c.items + 1] = split_line(c, PAD * 2 + text_width, left, right)
    c.line()
    if event.commits then
      for _, commit in ipairs(event.commits) do
        c.line({ { indent, nil }, { commit[1], "FathomHash" }, { "  " .. commit[2], nil } })
      end
    else
      for _, text in ipairs(wrap(event.body, text_width)) do
        md_rows[#md_rows + 1] = c.line({ { indent .. text, nil } })
      end
    end
  end
  c.line()
  c.line({ { indent .. string.rep("─", text_width), "FathomRule" } })
  c.line({ { indent, nil }, { "c", "FathomKey" }, { " write a comment on the PR", "FathomMuted" } })
  c.md_rows = md_rows
  return c
end

local function paint(buf, c)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, c.lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, span in ipairs(c.spans) do
    if span[3] > span[2] then
      vim.api.nvim_buf_set_extmark(buf, ns, span[1], span[2], { end_col = span[3], hl_group = span[4], priority = 200 })
    end
  end
end

-- Windows -----------------------------------------------------------------------

local function geometry()
  local width = math.min(vim.o.columns - 4, 130)
  local height = vim.o.lines - 4
  local header_h = 3
  local row = 0
  local col = math.floor((vim.o.columns - width) / 2)
  return {
    width = width,
    header = { relative = "editor", row = row, col = col, width = width, height = header_h },
    body = { relative = "editor", row = row + header_h + 2, col = col, width = width, height = height - header_h - 2 },
  }
end

local function draw()
  local g = geometry()
  paint(state.header_buf, render_header(g.width))
  if not state.body_drawn or state.posting then
    local body = render_body(g.width)
    state.items = body.items
    paint(state.body_buf, body)
    state.body_drawn = true
  end
  vim.api.nvim_win_set_config(state.header_win, g.header)
  vim.api.nvim_win_set_config(state.body_win, g.body)
end

local function close()
  if state.timer then
    state.timer:stop()
    state.timer:close()
    state.timer = nil
  end
  for _, win in ipairs({ state.body_win, state.header_win }) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
end

local function jump(delta)
  local row = vim.api.nvim_win_get_cursor(state.body_win)[1] - 1
  local target
  if delta > 0 then
    for _, r in ipairs(state.items) do
      if r > row then
        target = r
        break
      end
    end
  else
    for i = #state.items, 1, -1 do
      if state.items[i] < row then
        target = state.items[i]
        break
      end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(state.body_win, { target + 1, PAD })
    vim.cmd("normal! zt")
  end
end

local function scratch()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  return buf
end

local function scroll_to_end()
  local last = vim.api.nvim_buf_line_count(state.body_buf)
  vim.api.nvim_win_set_cursor(state.body_win, { last, PAD })
end

---Post a comment: it shows in the conversation at once and sends in the
---background. A failed one keeps its text; c reopens it.
local function post(event)
  event.status = "posting"
  state.posting = true
  state.body_drawn = false
  draw()
  scroll_to_end()
  vim.defer_fn(function()
    state.posting = false
    if vim.env.FATHOM_PROTO_FAIL == "comment" and not event.retried then
      event.status = "failed"
      event.error = "GitHub did not answer"
    else
      event.status = nil
      event.ago = "just now"
    end
    state.body_drawn = false
    draw()
  end, 1200)
end

function M.compose()
  -- A failed comment comes back for another try.
  local retry
  for _, event in ipairs(pr.timeline) do
    if event.status == "failed" then
      retry = event
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "fathom://pr-" .. pr.number .. "/comment")
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  if retry then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(retry.body, "\n"))
  end
  local body_cfg = vim.api.nvim_win_get_config(state.body_win)
  local height = 8
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = body_cfg.row + body_cfg.height - height - 2,
    col = body_cfg.col + PAD,
    width = math.min(body_cfg.width - PAD * 2, 84),
    height = height,
    border = "rounded",
    title = { { retry and " Retry comment on #" .. pr.number .. " " or " Comment on #" .. pr.number .. " ", "FloatTitle" } },
    footer = { { " :wq ", "FathomKey" }, { "posts  ", "FathomMuted" }, { ":q! ", "FathomKey" }, { "cancels ", "FathomMuted" } },
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
      vim.bo[buf].modified = false
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, true)
        end
        if vim.api.nvim_win_is_valid(state.body_win) then
          vim.api.nvim_set_current_win(state.body_win)
        end
        if text == "" then
          return
        end
        local event = retry
        if event then
          event.body, event.retried = text, true
        else
          event = { kind = "comment", author = "tjmisko", ago = "just now", body = text }
          table.insert(pr.timeline, event)
        end
        post(event)
      end)
    end,
  })
  vim.cmd("startinsert")
end

function M.open()
  setup_highlights()
  state = { header_buf = scratch(), body_buf = scratch(), refreshing = true, frame = 0 }
  -- Markdown highlighting for the description and comments, from treesitter.
  vim.bo[state.body_buf].filetype = "markdown"
  local g = geometry()
  state.header_win = vim.api.nvim_open_win(state.header_buf, false, vim.tbl_extend("force", g.header, {
    border = { "╭", "─", "╮", "│", "┤", "─", "├", "│" },
    title = { { " Pull request ", "FloatTitle" } },
    focusable = false,
    zindex = 50,
  }))
  state.body_win = vim.api.nvim_open_win(state.body_buf, true, vim.tbl_extend("force", g.body, {
    border = { "", "", "", "│", "╯", "─", "╰", "│" },
    footer = {
      { " ]] [[ ", "FathomKey" }, { "next, previous  ", "FathomMuted" },
      { "c ", "FathomKey" }, { "comment  ", "FathomMuted" },
      { "R ", "FathomKey" }, { "refresh  ", "FathomMuted" },
      { "gx ", "FathomKey" }, { "open on GitHub  ", "FathomMuted" },
      { "q ", "FathomKey" }, { "close ", "FathomMuted" },
    },
    footer_pos = "right",
    zindex = 50,
  }))
  for _, win in ipairs({ state.header_win, state.body_win }) do
    local wo = vim.wo[win]
    wo.number = false
    wo.relativenumber = false
    wo.signcolumn = "no"
    wo.cursorline = false
    wo.conceallevel = 2
    wo.wrap = false
    wo.fillchars = "eob: "
  end
  draw()
  vim.api.nvim_win_set_cursor(state.body_win, { 1, PAD })

  local o = { buffer = state.body_buf, nowait = true }
  vim.keymap.set("n", "q", close, o)
  vim.keymap.set("n", "]]", function() jump(1) end, o)
  vim.keymap.set("n", "[[", function() jump(-1) end, o)
  vim.keymap.set("n", "c", M.compose, o)
  vim.keymap.set("n", "R", function()
    state.refreshing = true
    vim.defer_fn(function() state.refreshing = false draw() end, 1500)
  end, o)
  vim.keymap.set("n", "gx", function()
    vim.notify("Would open https://github.com/" .. "tjmisko/fathom.nvim/pull/" .. pr.number, vim.log.levels.INFO)
  end, o)

  -- The refresh: the spinner turns while gh runs, then the header settles.
  state.timer = vim.uv.new_timer()
  state.timer:start(0, 80, vim.schedule_wrap(function()
    if not state.refreshing and not state.posting then
      return
    end
    state.frame = state.frame + 1
    draw()
  end))
  vim.defer_fn(function()
    state.refreshing = false
    if vim.api.nvim_win_is_valid(state.header_win) then
      draw()
    end
  end, tonumber(vim.env.FATHOM_PROTO_REFRESH_MS) or 2500)
end

if ... == nil then
  M.open()
end

return M
