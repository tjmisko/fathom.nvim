local H = dofile("tests/helpers.lua")
local eq, expect_match = H.eq, H.expect_match

local agent = require("fathom.agent")

local dir

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      dir = vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
    end,
    post_case = function()
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_get_name(buf):find(dir, 1, true) then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
      end
      vim.fn.delete(dir, "rf")
    end,
  },
})

local function draft(fields)
  return vim.tbl_extend("force", {
    id = "d1",
    type = "issue",
    anchor = { commit = "A", path = "lua/a.lua", side = "RIGHT", line = 3 },
    body = "Fix this.",
  }, fields or {})
end

local function trailing_whitespace(text)
  for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
    if line:match("%s$") then
      return line
    end
  end
  return nil
end

T["agent_detect"] = MiniTest.new_set()

local TMP = { "/tmp", "/var/folders/xy/T" }

T["agent_detect"]["should name Codex when the prompt is a .tmp file in ~/.codex/editor"] = function()
  eq(agent.agent_detect("/home/me/.codex/editor/.tmpXy12.md", {}, TMP), "Codex")
end

T["agent_detect"]["should name pi when the prompt is in a pi-editor temp dir"] = function()
  eq(agent.agent_detect("/tmp/pi-editor-AbC123/prompt.md", {}, TMP), "pi")
  eq(agent.agent_detect("/var/folders/xy/T/pi-editor-1/prompt.md", {}, TMP), "pi")
end

T["agent_detect"]["should name pi when AI_AGENT=pi or PI_CODING_AGENT is set and the buffer is a temp markdown file"] = function()
  eq(agent.agent_detect("/tmp/prompt-1.md", { AI_AGENT = "pi" }, TMP), "pi")
  eq(agent.agent_detect("/var/folders/xy/T/edit/prompt.md", { PI_CODING_AGENT = "1" }, TMP), "pi")
end

T["agent_detect"]["should name Claude Code when AI_AGENT starts with claude-code and the buffer is a temp markdown file"] = function()
  eq(agent.agent_detect("/tmp/claude-prompt-1234.md", { AI_AGENT = "claude-code_2.1.3" }, TMP), "Claude Code")
  eq(agent.agent_detect("/tmp/claude-prompt-1234.md", { AI_AGENT = "claude-code" }, TMP), "Claude Code")
end

T["agent_detect"]["should name Claude Code when CLAUDECODE=1 and the buffer is a temp markdown file"] = function()
  eq(agent.agent_detect("/tmp/claude-prompt-1234.md", { CLAUDECODE = "1" }, TMP), "Claude Code")
end

T["agent_detect"]["should not name an agent from the environment when the buffer is a source file"] = function()
  local envs = { { AI_AGENT = "pi" }, { PI_CODING_AGENT = "1" }, { AI_AGENT = "claude-code_2" }, { CLAUDECODE = "1" } }
  for _, env in ipairs(envs) do
    eq(agent.agent_detect("/home/me/project/lua/a.lua", env, TMP), nil)
    -- markdown, but not under a temp dir
    eq(agent.agent_detect("/home/me/project/README.md", env, TMP), nil)
    -- under a temp dir, but not markdown
    eq(agent.agent_detect("/tmp/scratch.lua", env, TMP), nil)
  end
end

T["agent_detect"]["should not name an agent when no environment variable is set"] = function()
  eq(agent.agent_detect("/tmp/claude-prompt-1234.md", {}, TMP), nil)
  eq(agent.agent_detect("/home/me/notes.md", {}, TMP), nil)
end

T["agent_detect"]["should ignore environment values that only look close"] = function()
  local path = "/tmp/prompt.md"
  eq(agent.agent_detect(path, { AI_AGENT = "" }, TMP), nil)
  eq(agent.agent_detect(path, { PI_CODING_AGENT = "" }, TMP), nil)
  eq(agent.agent_detect(path, { AI_AGENT = "pi-other" }, TMP), nil)
  eq(agent.agent_detect(path, { AI_AGENT = "my-claude-code" }, TMP), nil)
  eq(agent.agent_detect(path, { CLAUDECODE = "0" }, TMP), nil)
  eq(agent.agent_detect(path, { CLAUDECODE = "true" }, TMP), nil)
end

T["agent_detect"]["should not treat a directory that only shares a prefix with a temp dir as temp"] = function()
  eq(agent.agent_detect("/tmpfoo/prompt.md", { CLAUDECODE = "1" }, TMP), nil)
  eq(agent.agent_detect("/tmp/prompt.md", { CLAUDECODE = "1" }, { "/tmp/" }), "Claude Code")
  eq(agent.agent_detect("/tmp/prompt.md", { CLAUDECODE = "1" }, { "", "/" }), nil)
end

T["agent_detect"]["should find temp dirs from TMPDIR, /tmp and Neovim's tempname by default"] = function()
  local dirs = agent.temp_dirs_default({ TMPDIR = "/custom/tmp" })
  eq(vim.tbl_contains(dirs, "/custom/tmp"), true)
  eq(vim.tbl_contains(dirs, "/tmp"), true)
  eq(vim.tbl_contains(dirs, vim.fs.dirname(vim.fn.tempname())), true)
  eq(agent.agent_detect("/custom/tmp/claude-prompt.md", { TMPDIR = "/custom/tmp", CLAUDECODE = "1" }), "Claude Code")
  eq(agent.agent_detect(vim.fn.tempname() .. ".md", { CLAUDECODE = "1" }), "Claude Code")
end

T["agent_detect"]["should still find /tmp and Neovim's temp dir when TMPDIR is not set"] = function()
  local dirs = agent.temp_dirs_default({})
  eq(vim.tbl_contains(dirs, "/tmp"), true)
  eq(vim.tbl_contains(dirs, vim.fs.dirname(vim.fn.tempname())), true)
end

T["agent_detect"]["should not name an agent when the path only looks close"] = function()
  local cases = {
    "/tmp/pi-editor-1/other.md",
    "/tmp/pi-editor-1/prompt.md.bak",
    "/tmp/my-pi-editor/prompt.md",
    "/home/me/.codex/editor/tmp1.md",
    "/home/me/.codex/editor/.tmp1.txt",
    "/home/me/.codex/other/.tmp1.md",
    "/tmp/claude-prompt-1234.md",
    "",
  }
  for _, path in ipairs(cases) do
    eq(agent.agent_detect(path, {}, TMP), nil)
  end
  eq(agent.agent_detect(nil, { CLAUDECODE = "1" }, TMP), nil)
end

T["agent_detect"]["should name the agent when the path uses backslashes"] = function()
  eq(agent.agent_detect([[C:\Users\me\AppData\Local\Temp\pi-editor-9\prompt.md]], {}, TMP), "pi")
end

T["agent_name"] = MiniTest.new_set()

T["agent_name"]["should fall back to agent when no agent is detected"] = function()
  eq(agent.agent_name("/tmp/claude-prompt.md", {}), "agent")
  eq(agent.agent_name(nil, {}), "agent")
  eq(agent.agent_name("/tmp/pi-editor-1/prompt.md", {}), "pi")
end

T["agent_export"] = MiniTest.new_set()

T["agent_export"]["should put the body first and then a numbered list of drafts"] = function()
  local text = agent.agent_export({
    body = "Two things block the open.",
    drafts = {
      draft(),
      draft({ id = "d2", type = "suggestion", anchor = { commit = "A", path = "b.lua", side = "RIGHT", line = 4, line_end = 6 }, body = "Keep it." }),
    },
  }, "HEADER")
  eq(text, table.concat({
    "Two things block the open.",
    "",
    "HEADER",
    "",
    "1. **[ISSUE]** `lua/a.lua:3` - Fix this.",
    "2. **[SUGGESTION]** `b.lua:4-6` - Keep it.",
  }, "\n"))
end

T["agent_export"]["should mark old-side lines with ~ and file drafts with the path alone"] = function()
  local text = agent.agent_export({
    body = "",
    drafts = {
      draft({ anchor = { commit = "A", path = "a.lua", side = "LEFT", line = 2, line_end = 5 } }),
      draft({ id = "d2", anchor = { commit = "A", path = "a.lua", side = "LEFT", line = 7 } }),
      draft({ id = "d3", type = "praise", anchor = { commit = "A", path = "c.lua" }, body = "Nice." }),
    },
  }, "")
  expect_match(text, "`a.lua:~2-~5`", true)
  expect_match(text, "`a.lua:~7`", true)
  expect_match(text, "3. **[PRAISE]** `c.lua` - Nice.", true)
end

T["agent_export"]["should mark an outdated draft after its location and keep its old lines"] = function()
  local text = agent.agent_export({
    body = "",
    drafts = { draft({ outdated = true }), draft({ id = "d2", body = "Fresh." }) },
  }, "")
  eq(vim.split(text, "\n"), {
    "1. **[ISSUE]** `lua/a.lua:3` (outdated) - Fix this.",
    "2. **[ISSUE]** `lua/a.lua:3` - Fresh.",
  })
end

T["agent_export"]["should be empty when there is neither a body nor a draft"] = function()
  eq(agent.agent_export({ body = "", drafts = {} }, "HEADER"), "")
  eq(agent.agent_export({ body = "  \n ", drafts = {} }, "HEADER"), "")
  eq(agent.agent_export({}, "HEADER"), "")
end

T["agent_export"]["should send only the body when there are no drafts"] = function()
  eq(agent.agent_export({ body = "Looks good.", drafts = {} }, "HEADER"), "Looks good.")
end

T["agent_export"]["should skip drafts whose body is blank"] = function()
  local text = agent.agent_export({ body = "", drafts = { draft({ body = "   " }), draft({ id = "d2", body = "Real." }) } }, "")
  eq(text, "1. **[ISSUE]** `lua/a.lua:3` - Real.")
end

T["agent_export"]["should indent a draft's later lines under its item"] = function()
  local text = agent.agent_export({ body = "", drafts = { draft({ body = "First line.\n\nSecond paragraph.\n- a bullet" }) } }, "")
  eq(vim.split(text, "\n"), {
    "1. **[ISSUE]** `lua/a.lua:3` - First line.",
    "",
    "   Second paragraph.",
    "   - a bullet",
  })
end

T["agent_export"]["should name a reply's thread when it has no anchor"] = function()
  local reply = draft({ reply_to = "PRRT_1", type = "note" })
  reply.anchor = nil
  local text = agent.agent_export({ body = "", drafts = { reply } }, "")
  expect_match(text, "`reply to thread PRRT_1`", true)
end

T["agent_export"]["should not end any line in whitespace"] = function()
  local text = agent.agent_export({
    body = "Body line with trailing spaces   \nnext line\t\n\n  \nlast  ",
    drafts = { draft({ body = "Comment  \n  \n  indented continuation   " }) },
  }, "Header with spaces  \n\nmore  ")
  eq(trailing_whitespace(text), nil)
end

T["agent_export"]["should read the same after an agent strips trailing whitespace"] = function()
  local text = agent.agent_export({
    body = "Paragraph one.  \nstill one.\n\nParagraph two.",
    drafts = { draft({ body = "a\n\nb  " }), draft({ id = "d2", body = "c" }) },
  }, "H")
  local stripped = table.concat(vim.tbl_map(function(line)
    return (line:gsub("%s+$", ""))
  end, vim.split(text, "\n", { plain = true })), "\n")
  eq(stripped, text)
end

T["agent_export"]["should use the configured header when none is given"] = function()
  local header = require("fathom.config").get().export.header
  local text = agent.agent_export({ body = "", drafts = { draft() } })
  expect_match(text, vim.split(header, "\n")[1], true)
end

T["prompt_lines"] = MiniTest.new_set()

T["prompt_lines"]["should append after one blank line when the prompt has text"] = function()
  eq(agent.prompt_lines({ "draft" }, "export"), { "draft", "", "export" })
end

T["prompt_lines"]["should drop trailing blank and whitespace-only lines before appending"] = function()
  eq(agent.prompt_lines({ "draft", "", "   ", "\t" }, "a\nb"), { "draft", "", "a", "b" })
end

T["prompt_lines"]["should write only the export into an empty prompt"] = function()
  eq(agent.prompt_lines({}, "export"), { "export" })
  eq(agent.prompt_lines({ "" }, "export"), { "export" })
  eq(agent.prompt_lines({ "  ", "" }, "export"), { "export" })
end

T["agent_prompt_write"] = MiniTest.new_set()

T["agent_prompt_write"]["should append to the prompt buffer and save it"] = function()
  local path = dir .. "/prompt.md"
  vim.fn.writefile({ "fix the bug", "" }, path)
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local buf = vim.api.nvim_get_current_buf()
  local ok, err = agent.agent_prompt_write({ buf = buf, path = path }, "1. **[ISSUE]** `a:1` - x")
  eq({ ok, err }, { true, nil })
  eq(vim.fn.readfile(path), { "fix the bug", "", "1. **[ISSUE]** `a:1` - x" })
  eq(vim.bo[buf].modified, false)
end

T["agent_prompt_write"]["should write the file when the buffer is gone"] = function()
  local path = dir .. "/prompt.md"
  vim.fn.writefile({ "hello" }, path)
  local ok = agent.agent_prompt_write({ buf = 99999, path = path }, "export")
  eq(ok, true)
  eq(vim.fn.readfile(path), { "hello", "", "export" })
end

T["agent_prompt_write"]["should create the prompt file when it does not exist"] = function()
  local path = dir .. "/new.md"
  eq(agent.agent_prompt_write({ path = path }, "export"), true)
  eq(vim.fn.readfile(path), { "export" })
end

T["review_export"] = MiniTest.new_set()

T["review_export"]["should be the decision alone when nothing is written"] = function()
  eq(agent.review_export({ decision = "approve", body = "", drafts = {} }), "I approve these changes.")
  eq(agent.review_export({ decision = "changes", body = " \n", drafts = {} }), "I am requesting changes.")
  eq(agent.review_export({ decision = "comment", drafts = {} }), "I have reviewed these changes and have no comments.")
end

T["review_export"]["should put an approval or a request for changes before the rest"] = function()
  eq(agent.review_export({ decision = "approve", body = "Nice.", drafts = {} }), "I approve these changes.\n\nNice.")
  local text = agent.review_export({ decision = "changes", body = "", drafts = { draft({ body = "Fix it." }) } }, "HEADER")
  expect_match(text, "^I am requesting changes%.\n\nHEADER\n\n1%. ")
end

T["review_export"]["should leave a comment that has text as it is"] = function()
  local review = { decision = "comment", body = "Look at this.", drafts = { draft() } }
  eq(agent.review_export(review), agent.agent_export(review))
end

T["agent_prompt_write"]["should refuse when there is nothing to send"] = function()
  local path = dir .. "/prompt.md"
  local ok, err = agent.agent_prompt_write({ path = path }, "  ")
  eq(ok, nil)
  expect_match(err, "nothing to send")
  eq(vim.fn.filereadable(path), 0)
end

T["agent_prompt_write"]["should refuse when there is no target"] = function()
  local ok, err = agent.agent_prompt_write(nil, "export")
  eq(ok, nil)
  expect_match(err, "no prompt")
  ok, err = agent.agent_prompt_write({}, "export")
  eq(ok, nil)
  expect_match(err, "gone")
end

T["agent_prompt_write"]["should refuse a buffer without a file"] = function()
  local buf = vim.api.nvim_create_buf(false, true)
  local ok, err = agent.agent_prompt_write({ buf = buf }, "export")
  eq(ok, nil)
  expect_match(err, "no file")
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["agent_prompt_write"]["should report a prompt it cannot save"] = function()
  local path = dir .. "/missing-dir/prompt.md"
  local ok, err = agent.agent_prompt_write({ path = path }, "export")
  eq(ok, nil)
  expect_match(err, "could not write")
end

T["agent_session_end"] = MiniTest.new_set()

T["agent_session_end"]["should save and then quit with qall, never :cq, when it ends the session"] = function()
  local saved_cmd = vim.cmd
  local cmds = {}
  vim.cmd = function(cmd)
    table.insert(cmds, cmd)
  end
  local ok, quit = pcall(agent.agent_session_end)
  vim.cmd = saved_cmd
  eq({ ok, quit }, { true, true })
  eq(cmds, { "silent! wall", "qall" })
end

T["agent_session_end"]["should stay open and say so when Neovim cannot quit"] = function()
  local saved_quit, saved_notify = agent.quit, vim.notify
  local notes = {}
  agent.quit = function()
    error("E37: No write since last change")
  end
  vim.notify = function(msg)
    table.insert(notes, msg)
  end
  local quit = agent.agent_session_end()
  agent.quit, vim.notify = saved_quit, saved_notify
  eq(quit, false)
  expect_match(notes[1], "E37")
  expect_match(notes[1], ":qa %(not :cq%)")
end

T["prompt retry"] = MiniTest.new_set()

T["prompt retry"]["should put the prompt back as it was when it cannot be saved"] = function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. "/missing/prompt.md")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "draft" })
  local ok, err = require("fathom.agent").agent_prompt_write({ buf = buf }, "the review")
  eq(ok, nil)
  expect_match(err, "^could not save the prompt: E%d+")
  eq(err:find("\n", 1, true), nil)
  eq(vim.api.nvim_buf_get_lines(buf, 0, -1, false), { "draft" })
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["review_on_disk"] = MiniTest.new_set()

T["review_on_disk"]["should give the agent the lines its files have when the user edited above a comment"] = function()
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  H.git(root, "init", "-q", "--initial-branch=main")
  vim.fn.writefile({ "one", "two", "three" }, root .. "/a.lua")
  H.git(root, "add", "-A")
  H.git(root, "commit", "-q", "-m", "one")
  local commit = vim.trim(H.git(root, "rev-parse", "HEAD"))
  vim.fn.writefile({ "new", "one", "two", "three" }, root .. "/a.lua")
  local function draft(fields)
    return vim.tbl_extend("force", { id = "d", type = "note", body = "b", anchor = { path = "a.lua", side = "RIGHT", line = 2, line_end = 3, commit = commit } }, fields or {})
  end
  local review = { body = "", drafts = { draft(), draft({ outdated = true }) } }
  local moved = agent.review_on_disk(review, { worktree = root })
  eq({ moved.drafts[1].anchor.line, moved.drafts[1].anchor.line_end }, { 3, 4 })
  eq(moved.drafts[2].anchor.line, 2)
  eq(review.drafts[1].anchor.line, 2)
  eq(agent.review_on_disk(review, { kind = "local", worktree = root }), review)
  vim.fn.delete(root, "rf")
end

return T
