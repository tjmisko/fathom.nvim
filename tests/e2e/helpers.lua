-- What the e2e files share. Loading this file gives a file its own child
-- Neovim (E.child), the expectations of tests/helpers.lua (E.eq, ...) and the
-- helpers below, all in one table:
--   local E = dofile("tests/e2e/helpers.lua")()
--   local child, eq = E.child, E.eq
-- Strings in UPPER case are Lua expressions to evaluate in the child.
return function()
  local E = dofile("tests/helpers.lua")
  local child = MiniTest.new_child_neovim()
  E.child = child

  ---@type string|nil the directory the child's XDG dirs live under
  local xdg_root = nil

  ---Make the scratch directory the child's XDG dirs point at, so reviews,
  ---marks and caches never touch the real ones. Call once per file, at load;
  ---E.restart applies it (every file loads before any child starts).
  ---@return string
  function E.sandbox()
    xdg_root = vim.fn.tempname()
    vim.fn.mkdir(xdg_root, "p")
    return xdg_root
  end

  ---A new empty directory, symlinks resolved: git names the resolved path
  ---(macOS's /var is /private/var), and tests compare against it.
  ---@return string
  function E.tempdir()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    return assert(vim.uv.fs_realpath(dir))
  end

  ---Write `files` (name to lines) into `dir`.
  ---@param dir string
  ---@param files table<string, string[]>
  function E.files_write(dir, files)
    for name, lines in pairs(files) do
      vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. name), "p")
      vim.fn.writefile(lines, dir .. "/" .. name)
    end
  end

  ---A new repository on main with `committed` in its one commit, then
  ---`working` written over it and left uncommitted.
  ---@param committed table<string, string[]>
  ---@param working table<string, string[]>|nil
  ---@return string dir
  function E.repo_with_changes(committed, working)
    local dir = E.tempdir()
    E.git(dir, "init", "-q", "--initial-branch=main")
    E.files_write(dir, committed)
    E.git(dir, "add", "-A")
    E.git(dir, "commit", "-q", "-m", "committed")
    E.files_write(dir, working or {})
    return dir
  end

  ---(Re)start the child in `dir`: the sandbox's XDG dirs, no agent in the
  ---environment, a 40x160 screen.
  ---@param dir string
  function E.restart(dir)
    if xdg_root then
      for _, kind in ipairs({ "DATA", "STATE", "CACHE", "CONFIG" }) do
        vim.env["XDG_" .. kind .. "_HOME"] = xdg_root .. "/" .. kind:lower()
      end
    end
    -- The suite may itself run under an agent, whose variables would make a
    -- markdown buffer in a temp dir pass for its prompt. Cases that want an
    -- agent set them.
    vim.env.AI_AGENT = nil
    vim.env.CLAUDECODE = nil
    vim.env.PI_CODING_AGENT = nil
    child.restart({ "-u", "tests/e2e/child_init.lua", "-i", "NONE" })
    child.o.lines = 40
    child.o.columns = 160
    child.cmd("cd " .. vim.fn.fnameescape(dir))
  end

  ---A test set whose cases each start from an empty sandbox. `start` makes
  ---the case's repository, which the child is restarted in and which is
  ---deleted after the case; `before` and `after` run around each case.
  ---@param spec { start?: fun(): string, before?: fun(), after?: fun() }
  ---@return table
  function E.suite(spec)
    if not xdg_root then
      E.sandbox()
    end
    local case_dir = nil
    return MiniTest.new_set({
      hooks = {
        pre_case = function()
          for _, kind in ipairs({ "data", "state", "cache" }) do
            vim.fn.delete(xdg_root .. "/" .. kind, "rf")
          end
          if spec.start then
            case_dir = spec.start()
            E.restart(case_dir)
          end
          if spec.before then
            spec.before()
          end
        end,
        post_case = function()
          if spec.after then
            spec.after()
          end
          if case_dir then
            vim.fn.delete(case_dir, "rf")
            case_dir = nil
          end
        end,
        post_once = function()
          child.stop()
          vim.fn.delete(xdg_root, "rf")
        end,
      },
    })
  end

  -- The finish screen as shown: header, then the list with what is drawn over
  -- it (flags at the right end, code and issues below), ids left out.
  E.FINISH_TEXT = [[(function()
    local screen = require("fathom.ui.finish")._current()
    if not screen then return "" end
    local function text_of(chunks)
      return table.concat(vim.tbl_map(function(chunk) return chunk[1] end, chunks))
    end
    local out = vim.api.nvim_buf_get_lines(screen.frame.header_buf, 0, -1, false)
    local buf = screen.frame.list_buf
    for row, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      local _, size = require("fathom.ui.finish_list").heading_id(line)
      local text, below = line:sub((size or 0) + 1), {}
      for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, { row - 1, 0 }, { row - 1, -1 }, { details = true })) do
        if mark[4].virt_text then text = text .. "  " .. vim.trim(text_of(mark[4].virt_text)) end
        for _, chunks in ipairs(mark[4].virt_lines or {}) do table.insert(below, text_of(chunks)) end
      end
      table.insert(out, text)
      vim.list_extend(out, below)
    end
    return table.concat(out, "\n")
  end)()]]

  ---Wait until `expression` is true in the child, letting the child's loop
  ---run between checks (a hit-enter prompt is answered); error after
  ---`timeout_ms` (5s) naming `what`.
  ---@param expression string
  ---@param what string
  ---@param timeout_ms integer|nil
  function E.wait_for(expression, what, timeout_ms)
    local give_up_at_ns = vim.uv.hrtime() + (timeout_ms or 5000) * 1000000
    while child.is_blocked() or not child.lua_get(expression) do
      if child.is_blocked() then
        child.type_keys("<CR>")
      end
      if vim.uv.hrtime() > give_up_at_ns then
        error("gave up waiting for " .. what)
      end
      vim.uv.sleep(40)
    end
  end

  ---The review is usable: the cursor is in codediff's modified pane, the
  ---file has loaded, and fathom's keys are on it.
  E.READY = [[(function()
    local loaded, lifecycle = pcall(require, "codediff.ui.lifecycle")
    if not loaded then return false end
    local _, buf_modified = lifecycle.get_buffers(vim.api.nvim_get_current_tabpage())
    if buf_modified == nil or vim.api.nvim_get_current_buf() ~= buf_modified then return false end
    return vim.api.nvim_buf_line_count(0) > 1 and vim.fn.maparg("]n", "n") ~= ""
  end)()]]

  ---Wait for READY on `path`. Checked as one expression: right after a file
  ---switch the old buffer still looks ready.
  ---@param path string
  function E.wait_ready(path)
    E.wait_for(string.format([[%s and require("fathom.diff_tab").cursor_position() == %q]], E.READY, path), "the review ready on " .. path, 15000)
  end

  ---The open review's drafts (a list, empty without a review).
  E.DRAFTS = [[(require("fathom.drafts").review_current() or { drafts = {} }).drafts]]

  ---The draft of the open review whose id `id_expression` evaluates to, or
  ---an empty table.
  ---@param id_expression string
  ---@return string
  function E.draft_expr(id_expression)
    return string.format([[(require("fathom.core.review").review_draft_find(require("fathom.drafts").review_current() or { drafts = {} }, %s) or {})]], id_expression)
  end

  ---Every draft as "type@path:line" or "type@path:line-end", comma separated.
  E.DRAFT_SUMMARY = [[table.concat(vim.tbl_map(function(draft)
    local anchor = draft.anchor or {}
    local range = tostring(anchor.line or 0) .. (anchor.line_end and ("-" .. anchor.line_end) or "")
    return draft.type .. "@" .. (anchor.path or "?") .. ":" .. range
  end, ]] .. E.DRAFTS .. [[), ",")]]

  ---How many of fathom's signs and lines are on the current buffer.
  E.MARK_COUNT = [[#vim.api.nvim_buf_get_extmarks(0, require("fathom.ui.signs").namespace, 0, -1, {})]]

  ---The cursor is typing in a float (the compose float).
  E.IN_POPUP = [[vim.fn.mode() == "i" and vim.api.nvim_win_get_config(0).relative ~= ""]]
  ---The cursor is back in Normal mode in an ordinary window.
  E.BACK_IN_DIFF = [[vim.fn.mode() == "n" and vim.api.nvim_win_get_config(0).relative == ""]]

  ---The file panel's text: the one ordinary window of the review's tab that
  ---shows neither diff buffer ("" when there is none).
  E.EXPLORER_TEXT = [[(function()
    local tab = vim.api.nvim_get_current_tabpage()
    local buf_original, buf_modified = require("codediff.ui.lifecycle").get_buffers(tab)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
      local buf = vim.api.nvim_win_get_buf(win)
      local is_panel = buf ~= buf_original and buf ~= buf_modified and vim.api.nvim_win_get_config(win).relative == ""
      if is_panel then return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
    end
    return ""
  end)()]]

  ---The first line of the file panel with `text` in it, "" when none has.
  ---@param text string
  ---@return string
  function E.panel_row(text)
    local rows = child.lua_get(E.EXPLORER_TEXT)
    return rows:match("[^\n]*" .. vim.pesc(text) .. "[^\n]*") or ""
  end

  return E
end
