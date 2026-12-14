-- Prototype of the review finish screen, with mock data. Self-contained:
--   proto/run finish
-- Two floats that read as one box: a pinned header (what is reviewed, the
-- decision, where it goes, and the send line that turns into the status) and a
-- scrolling list (the review body, then the comments).
local M = {}

local ns = vim.api.nvim_create_namespace("fathom_proto_finish")

local WIDTH = 84
local PAD = 2
local TYPE_COL = 12 -- type column width
local TEXT_COL = PAD + TYPE_COL -- where paths and comment text start
local SPINNER = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

-- Mock review -----------------------------------------------------------------

local review = {
  number = 18,
  title = "Run the PR fetch in the background",
  repo = "tjmisko/fathom.nvim",
  commit = "a1b2c3d",
  branch = "feat/background-fetch",
  body = "Two things block the open path: the gh call and the fetch both run before anything draws. The rest are small.",
  comments = {
    {
      type = "issue",
      path = "lua/fathom/pr.lua",
      line = 832,
      line_end = 834,
      code = {
        "local pr = vim.json.decode(must({",
        '  "gh", "pr", "view", tostring(number), "-R", repo.slug, "--json", "title,body",',
        "}, { cwd = repo.root }))",
      },
      body = "This blocks the open on gh. Draw from the cache first and refresh the title and body in the background; nothing below needs them before the diff is up.",
    },
    {
      type = "issue",
      path = "lua/fathom/pr.lua",
      line = 838,
      line_end = 841,
      code = {
        "must({",
        '  "git", "-C", repo.root, "fetch", "--quiet", remote,',
        '  string.format("+refs/pull/%d/head:refs/remotes/%s/pr/%d", number, remote, number),',
        "})",
      },
      body = "Second fetch in a row. Fold the head branch into this one refspec list, so it is one round trip.",
    },
    {
      type = "suggestion",
      path = "lua/fathom/pr.lua",
      line = 851,
      code = { 'progress.set(label .. "creating a worktree…")' },
      body = "Keep the worktree around after the review ends; reopening the same PR should skip this entirely.",
    },
    {
      type = "reply",
      path = "lua/fathom/store.lua",
      line = 23,
      to = "octocat",
      code = { "local function generate_id()" },
      body = "Agreed, but keep the ids stable across reloads; the export refers to them.",
    },
    {
      type = "praise",
      path = "lua/fathom/progress.lua",
      code = {},
      body = "The spinner in the corner is exactly right. Keep it.",
    },
  },
}

-- Highlights ------------------------------------------------------------------

local function hl_get(name)
  return vim.api.nvim_get_hl(0, { name = name, link = false })
end

local function setup_highlights()
  local bg = hl_get("NormalFloat").bg or hl_get("Normal").bg or 0x1e1e2e
  local function pill(name, from)
    vim.api.nvim_set_hl(0, name, { fg = bg, bg = hl_get(from).fg, bold = true })
  end
  pill("FathomPillComment", "DiagnosticInfo")
  pill("FathomPillChanges", "DiagnosticError")
  pill("FathomPillApprove", "DiagnosticOk")

  -- Colors only: most themes italicize Comment and the Diagnostic groups.
  local function fg_of(name, from, extra)
    vim.api.nvim_set_hl(0, name, vim.tbl_extend("force", { fg = hl_get(from).fg }, extra or {}))
  end
  fg_of("FathomMuted", "Comment")
  fg_of("FathomFaint", "NonText")
  fg_of("FathomKey", "Special")
  fg_of("FathomBar", "Special")
  fg_of("FathomOn", "DiagnosticOk")
  fg_of("FathomOk", "DiagnosticOk")
  fg_of("FathomError", "DiagnosticError")
  fg_of("FathomBusy", "DiagnosticWarn")
  fg_of("FathomTitle", "Title", { bold = true })
  fg_of("FathomAction", "Title", { bold = true })
  fg_of("FathomTypeIssue", "DiagnosticError")
  fg_of("FathomTypeSuggestion", "DiagnosticInfo")
  fg_of("FathomTypeNote", "DiagnosticHint")
  fg_of("FathomTypePraise", "DiagnosticOk")
  fg_of("FathomTypeReply", "DiagnosticWarn")
  vim.api.nvim_set_hl(0, "FathomRule", { link = "FloatBorder" })
end

-- Model -----------------------------------------------------------------------

local DECISIONS = {
  { id = "comment", key = "c", label = "Comment", pill = "FathomPillComment", verb = "comment on GitHub", done = "commented on GitHub" },
  { id = "changes", key = "r", label = "Request changes", pill = "FathomPillChanges", verb = "request changes on GitHub", done = "requested changes on GitHub" },
  { id = "approve", key = "a", label = "Approve", pill = "FathomPillApprove", verb = "approve on GitHub", done = "approved on GitHub" },
}

local DESTINATIONS = {
  { id = "prompt", key = "p", label = "Agent prompt", verb = "send to the agent", done = "sent to the agent", ms = 80 },
  { id = "github", key = "g", label = "GitHub", ms = 1400 },
  { id = "clipboard", key = "y", label = "Clipboard", verb = "copy to the clipboard", done = "copied", ms = 40 },
}

local state

local function decision()
  for _, d in ipairs(DECISIONS) do
    if d.id == state.decision then
      return d
    end
  end
end

local function enabled_destinations()
  local out = {}
  for _, d in ipairs(DESTINATIONS) do
    if state.send[d.id] and (d.id ~= "prompt" or state.has_prompt) then
      table.insert(out, d)
    end
  end
  return out
end

local function verb_of(d, done)
  if d.id == "github" then
    return done and decision().done or decision().verb
  end
  return done and d.done or d.verb
end

local function sentence(parts)
  local text
  if #parts == 1 then
    text = parts[1]
  else
    text = table.concat(parts, ", ", 1, #parts - 1) .. " and " .. parts[#parts]
  end
  return text:sub(1, 1):upper() .. text:sub(2)
end

local function blocker()
  if #enabled_destinations() == 0 then
    return state.has_prompt and "Choose where it goes: p, g or y" or "Choose where it goes: g or y"
  end
  if state.send.github and state.decision == "changes" and state.body == "" and #review.comments == 0 then
    return "Requesting changes needs a review body or a comment"
  end
  return nil
end

-- Canvas ------------------------------------------------------------------------

local function new_canvas()
  local c = { lines = {}, spans = {}, snippets = {} }
  ---Append one line built from { text, group } chunks; returns its 0-based row.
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

local function wrap(text, width)
  local out, current = {}, ""
  for word in text:gmatch("%S+") do
    if current == "" then
      current = word
    elseif vim.fn.strdisplaywidth(current .. " " .. word) <= width then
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

local function truncate(text, width)
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  return vim.fn.strcharpart(text, 0, width - 1) .. "…"
end

local function spaces(n)
  return string.rep(" ", math.max(n, 0))
end

local function width_of(s)
  return vim.fn.strdisplaywidth(s)
end

local function range_text(comment)
  if not comment.line then
    return "file"
  end
  if comment.line_end and comment.line_end ~= comment.line then
    return string.format("%d–%d", comment.line, comment.line_end)
  end
  return tostring(comment.line)
end

local function paint(buf, c)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, c.lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, span in ipairs(c.spans) do
    if span[3] > span[2] then
      vim.api.nvim_buf_set_extmark(buf, ns, span[1], span[2], { end_col = span[3], hl_group = span[4] })
    end
  end
  for _, sn in ipairs(c.snippets) do
    local src = table.concat(sn.code, "\n")
    local ok, parser = pcall(vim.treesitter.get_string_parser, src, sn.lang)
    local query = ok and vim.treesitter.query.get(sn.lang, "highlights")
    if query then
      for id, node in query:iter_captures(parser:parse()[1]:root(), src) do
        local sr, sc, er, ec = node:range()
        local r = sn.rows[sr + 1]
        if sr == er and r then
          pcall(vim.api.nvim_buf_set_extmark, buf, ns, r.row, r.col + sc, {
            end_col = math.min(r.col + ec, r.limit),
            hl_group = "@" .. query.captures[id] .. "." .. sn.lang,
            priority = 110,
          })
        end
      end
    end
  end
end

-- Header ------------------------------------------------------------------------

local function status_line(c)
  local s = state
  local pad = { spaces(PAD), nil }
  if s.sending then
    local chunks = { pad }
    for i, d in ipairs(s.sending) do
      if i > 1 then
        table.insert(chunks, { "   ", nil })
      end
      if d.status == "busy" then
        table.insert(chunks, { SPINNER[s.frame % #SPINNER + 1] .. " ", "FathomBusy" })
        table.insert(chunks, { verb_of(d.dest, false) .. "…", "FathomMuted" })
      elseif d.status == "ok" then
        table.insert(chunks, { "✓ ", "FathomOk" })
        table.insert(chunks, { verb_of(d.dest, true), nil })
      else
        table.insert(chunks, { "✗ ", "FathomError" })
        table.insert(chunks, { d.error, "FathomError" })
      end
    end
    return c.line(chunks)
  end
  if s.failed then
    return c.line({ pad, { "⏎", "FathomKey" }, { "  Retry: " .. s.failed, "FathomError" } })
  end
  local blocked = blocker()
  if blocked then
    return c.line({ pad, { blocked, "FathomError" } })
  end
  local parts = {}
  for _, d in ipairs(enabled_destinations()) do
    table.insert(parts, verb_of(d, false))
  end
  return c.line({ pad, { "⏎", "FathomKey" }, { "  " .. sentence(parts), "FathomAction" } })
end

local function render_header()
  local s = state
  local c = new_canvas()
  local pad = { spaces(PAD), nil }

  c.line({ pad, { "#" .. review.number, "FathomMuted" }, { " ", nil }, { review.title, "FathomTitle" } })

  local count = #review.comments .. " comments"
  local left = review.repo .. "  " .. review.commit .. " ← " .. review.branch
  c.line({
    pad,
    { review.repo, "FathomMuted" },
    { "  ", nil },
    { review.commit, "FathomKey" },
    { " ← ", "FathomFaint" },
    { review.branch, "FathomMuted" },
    { spaces(WIDTH - PAD * 2 - width_of(left) - #count), nil },
    { count, "FathomMuted" },
  })

  local chunks = { pad, { "Decision  ", "FathomMuted" } }
  for _, d in ipairs(DECISIONS) do
    local chosen = d.id == s.decision
    -- The key sits inside the label's box, so a chosen decision is one block.
    if chosen then
      table.insert(chunks, { " " .. d.key .. " " .. d.label .. " ", d.pill })
    else
      table.insert(chunks, { " ", nil })
      table.insert(chunks, { d.key, "FathomKey" })
      table.insert(chunks, { " " .. d.label .. " ", "FathomFaint" })
    end
    table.insert(chunks, { " ", nil })
  end
  c.line(chunks)

  chunks = { pad, { "Send to  ", "FathomMuted" }, { " ", nil } }
  for _, d in ipairs(DESTINATIONS) do
    if d.id ~= "prompt" or s.has_prompt then
      local on = s.send[d.id]
      table.insert(chunks, { d.key, "FathomKey" })
      table.insert(chunks, { " ", nil })
      table.insert(chunks, { on and "●" or "○", on and "FathomOn" or "FathomFaint" })
      table.insert(chunks, { " " .. d.label, on and "Normal" or "FathomFaint" })
      table.insert(chunks, { "   ", nil })
    end
  end
  c.line(chunks)

  status_line(c)
  return c
end

-- List --------------------------------------------------------------------------

local function render_snippet(c, comment, bar)
  local first = comment.line or 1
  local num_width = #tostring(first + #comment.code - 1)
  local rows = {}
  for i, code in ipairs(comment.code) do
    local num = string.format("%" .. num_width .. "d", first + i - 1)
    local shown = truncate(code, WIDTH - TEXT_COL - num_width - 2 - PAD)
    local lead = bar[1] .. spaces(TEXT_COL - 1)
    local row = c.line({ bar, { spaces(TEXT_COL - 1), nil }, { num, "FathomFaint" }, { "  ", nil }, { shown, nil } })
    local col = #lead + #num + 2
    table.insert(rows, { row = row, col = col, limit = col + #shown })
  end
  if #rows > 0 then
    table.insert(c.snippets, { rows = rows, code = comment.code, lang = "lua" })
  end
end

local function render_list()
  local s = state
  local c = new_canvas()
  c.items = {}
  local inner = WIDTH - PAD * 2

  -- Item 0: the review body.
  local body_selected = s.cursor == 0
  local bar = { body_selected and "▌" or " ", "FathomBar" }
  c.items[0] = c.line({
    bar,
    { spaces(PAD - 1), nil },
    { "review", "FathomMuted" },
    { spaces(TYPE_COL - 6), nil },
    { "Review body", body_selected and "FathomTitle" or nil },
    { spaces(inner - TYPE_COL - 11 - 6), nil },
    { "e", "FathomKey" },
    { " edit", "FathomMuted" },
  })
  local body = s.body ~= "" and wrap(s.body, WIDTH - TEXT_COL - PAD) or { "No review body." }
  for _, text in ipairs(body) do
    c.line({ bar, { spaces(TEXT_COL - 1), nil }, { text, s.body == "" and "FathomFaint" or nil } })
  end
  c.line()

  for i, comment in ipairs(review.comments) do
    local selected = i == s.cursor
    bar = { selected and "▌" or " ", "FathomBar" }
    local dir, base = comment.path:match("^(.-)([^/]+)$")
    local range = range_text(comment)
    local tail = comment.to and ("to @" .. comment.to .. "   ") or ""
    local gap = WIDTH - PAD - TEXT_COL - #comment.path - #tail - width_of(range)
    local type_group = "FathomType" .. comment.type:sub(1, 1):upper() .. comment.type:sub(2)
    local head = {
      bar,
      { spaces(PAD - 1), nil },
      { comment.type, type_group },
      { spaces(TYPE_COL - #comment.type), nil },
      { dir, "FathomMuted" },
      { base, selected and "FathomTitle" or nil },
      { spaces(gap), nil },
    }
    if tail ~= "" then
      table.insert(head, { tail, "FathomMuted" })
    end
    table.insert(head, { range, "FathomMuted" })
    c.items[i] = c.line(head)

    if s.expanded[i] then
      if #comment.code > 0 then
        render_snippet(c, comment, bar)
        c.line({ bar })
      end
      for _, text in ipairs(wrap(comment.body, WIDTH - TEXT_COL - PAD)) do
        c.line({ bar, { spaces(TEXT_COL - 1), nil }, { text, nil } })
      end
    else
      local first = truncate(comment.body, WIDTH - TEXT_COL - PAD)
      c.line({ bar, { spaces(TEXT_COL - 1), nil }, { first, selected and nil or "FathomMuted" } })
    end
    c.line()
  end
  table.remove(c.lines) -- no trailing blank line
  return c
end

-- Windows -----------------------------------------------------------------------

local function layout(header_h, list_h)
  local max_list = vim.o.lines - header_h - 6
  list_h = math.max(3, math.min(list_h, max_list))
  local total = header_h + 1 + list_h + 1 -- border top + rule + list + border bottom
  local row = math.max(0, math.floor((vim.o.lines - total) / 2) - 1)
  local col = math.floor((vim.o.columns - WIDTH) / 2)
  return {
    header = { relative = "editor", row = row, col = col, width = WIDTH, height = header_h },
    list = { relative = "editor", row = row + header_h + 2, col = col, width = WIDTH, height = list_h },
  }
end

local function draw()
  local s = state
  local header = render_header()
  local list = render_list()
  s.items = list.items
  paint(s.header_buf, header)
  paint(s.list_buf, list)

  local l = layout(#header.lines, #list.lines)
  vim.api.nvim_win_set_config(s.header_win, l.header)
  vim.api.nvim_win_set_config(s.list_win, l.list)

  local row = s.items[s.cursor]
  if row and vim.api.nvim_get_current_win() == s.list_win then
    vim.api.nvim_win_set_cursor(s.list_win, { row + 1, TEXT_COL })
  end
end

local function close()
  if state.timer then
    state.timer:stop()
    state.timer:close()
    state.timer = nil
  end
  for _, win in ipairs({ state.list_win, state.header_win }) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
end

-- Sending: each destination reports on the status line. GitHub is slow; the
-- others finish at once. FATHOM_PROTO_FAIL=github makes GitHub fail.

local function send()
  if state.sending or blocker() then
    return
  end
  state.failed = nil
  state.sending = {}
  for _, d in ipairs(enabled_destinations()) do
    table.insert(state.sending, { dest = d, status = "busy" })
  end
  state.frame = 0
  state.timer = vim.uv.new_timer()
  state.timer:start(0, 80, vim.schedule_wrap(function()
    if not state.sending then
      return
    end
    state.frame = state.frame + 1
    draw()
  end))
  for _, entry in ipairs(state.sending) do
    vim.defer_fn(function()
      if vim.env.FATHOM_PROTO_FAIL == entry.dest.id then
        entry.status = "error"
        entry.error = "GitHub: secondary rate limit, try again in a minute"
      else
        entry.status = "ok"
      end
      local busy, failed = false, {}
      for _, e in ipairs(state.sending) do
        busy = busy or e.status == "busy"
        if e.status == "error" then
          table.insert(failed, verb_of(e.dest, false))
        end
      end
      draw()
      if busy then
        return
      end
      state.timer:stop()
      if #failed > 0 then
        -- Keep the result on screen; Enter retries only what failed.
        vim.defer_fn(function()
          for _, e in ipairs(state.sending) do
            if e.status == "ok" then
              state.send[e.dest.id] = false
            end
          end
          state.sending = nil
          state.failed = table.concat(failed, ", ")
          draw()
        end, 1500)
        return
      end
      vim.defer_fn(close, 900)
    end, entry.dest.ms)
  end
end

local function map(lhs, fn)
  vim.keymap.set("n", lhs, fn, { buffer = state.list_buf, nowait = true })
end

local function edit_body()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, wrap(state.body, WIDTH - 8))
  vim.api.nvim_buf_set_name(buf, "fathom://review-body")
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].filetype = "markdown"
  local cfg = vim.api.nvim_win_get_config(state.list_win)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    row = cfg.row,
    col = cfg.col + 2,
    width = WIDTH - 4,
    height = 5,
    border = "rounded",
    title = " Review body ",
    footer = { { " :w saves ", "FathomMuted" } },
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].wrap = true
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      state.body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), " "))
      vim.bo[buf].modified = false
      vim.api.nvim_win_close(win, true)
      vim.api.nvim_set_current_win(state.list_win)
      draw()
    end,
  })
end

local function setup_keys()
  local function set(fn)
    return function()
      if state.sending then
        return
      end
      fn()
      draw()
    end
  end
  for _, d in ipairs(DECISIONS) do
    map(d.key, set(function() state.decision = d.id end))
  end
  for _, d in ipairs(DESTINATIONS) do
    map(d.key, set(function()
      if d.id ~= "prompt" or state.has_prompt then
        state.send[d.id] = not state.send[d.id]
        state.failed = nil
      end
    end))
  end
  local function move(delta)
    return function()
      state.cursor = math.max(0, math.min(#review.comments, state.cursor + delta))
      draw()
    end
  end
  map("j", move(1))
  map("k", move(-1))
  map("<Down>", move(1))
  map("<Up>", move(-1))
  map("G", function() state.cursor = #review.comments draw() end)
  map("<Space>", function()
    if state.cursor > 0 then
      state.expanded[state.cursor] = not state.expanded[state.cursor]
    end
    draw()
  end)
  map("e", edit_body)
  map("o", function()
    local cmt = review.comments[state.cursor]
    if cmt then
      close()
      vim.notify("Would open " .. cmt.path .. ":" .. range_text(cmt) .. " in the diff", vim.log.levels.INFO)
    end
  end)
  map("<CR>", send)
  map("q", function() close() vim.notify("Paused; drafts kept", vim.log.levels.INFO) end)
  map("x", function() close() vim.notify("Archived 5 drafts; :Fathom restore brings them back", vim.log.levels.INFO) end)

  -- Keep the cursor off the labels: never left of the text column.
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = state.list_buf,
    callback = function()
      local pos = vim.api.nvim_win_get_cursor(0)
      local len = #(vim.api.nvim_get_current_line())
      local min = math.min(TEXT_COL, math.max(len - 1, 0))
      if pos[2] < min then
        vim.api.nvim_win_set_cursor(0, { pos[1], min })
      end
    end,
  })
end

local function scratch()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  return buf
end

local function style(win)
  local wo = vim.wo[win]
  wo.cursorline = false
  wo.number = false
  wo.relativenumber = false
  wo.signcolumn = "no"
  wo.wrap = false
  wo.scrolloff = 2
end

function M.open(opts)
  opts = opts or {}
  setup_highlights()
  local from_agent = opts.from_agent ~= false
  state = {
    header_buf = scratch(),
    list_buf = scratch(),
    decision = "changes",
    has_prompt = from_agent,
    send = { prompt = from_agent, github = not from_agent, clipboard = false },
    body = review.body,
    cursor = 1,
    expanded = { [1] = true },
  }
  local l = layout(5, 20)
  -- One box from two windows: the header's bottom border is the rule between
  -- them, and the list has no top border.
  state.header_win = vim.api.nvim_open_win(state.header_buf, false, vim.tbl_extend("force", l.header, {
    border = { "╭", "─", "╮", "│", "┤", "─", "├", "│" },
    title = { { " Finish review ", "FloatTitle" } },
    title_pos = "left",
    focusable = false,
    zindex = 50,
  }))
  state.list_win = vim.api.nvim_open_win(state.list_buf, true, vim.tbl_extend("force", l.list, {
    border = { "", "", "", "│", "╯", "─", "╰", "│" },
    footer = {
      { " j/k ", "FathomKey" }, { "move  ", "FathomMuted" },
      { "space ", "FathomKey" }, { "expand  ", "FathomMuted" },
      { "o ", "FathomKey" }, { "open in diff  ", "FathomMuted" },
      { "q ", "FathomKey" }, { "pause  ", "FathomMuted" },
      { "x ", "FathomKey" }, { "discard ", "FathomMuted" },
    },
    footer_pos = "right",
    zindex = 50,
  }))
  style(state.header_win)
  style(state.list_win)
  setup_keys()
  draw()

  local group = vim.api.nvim_create_augroup("fathom_proto_finish", { clear = true })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if vim.api.nvim_win_is_valid(state.list_win) then
        draw()
      end
    end,
  })
  -- Closing either window closes both.
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = { tostring(state.list_win), tostring(state.header_win) },
    callback = function()
      vim.schedule(close)
    end,
  })
end

if ... == nil then
  M.open({ from_agent = vim.env.FATHOM_PROTO_FROM ~= "shell" })
end

return M
