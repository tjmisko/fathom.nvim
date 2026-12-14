-- diff_tab.lua against codediff stand-ins: the unit runner has no codediff,
-- so each case puts the lifecycle module it needs into package.loaded.
local helpers = dofile("tests/helpers.lua")
local eq = helpers.eq

local diff_tab = require("fathom.diff_tab")

local LIFECYCLE_MODULE = "codediff.ui.lifecycle"

-- Each case gets a left window and a right one holding the "modified" buffer.
---@type integer, integer, integer
local win_left, win_right, buf_right

---Stand in for codediff's lifecycle module until the case ends.
---@param lifecycle table
local function lifecycle_use(lifecycle)
  package.loaded[LIFECYCLE_MODULE] = lifecycle
end

---A lifecycle whose session has `win_right` as its modified window.
---@return table
local function lifecycle_with_session()
  return {
    get_session = function()
      return { modified_win = win_right }
    end,
  }
end

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      win_left = vim.api.nvim_get_current_win()
      buf_right = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(buf_right, 0, -1, false, { "the modified side" })
      win_right = vim.api.nvim_open_win(buf_right, false, { split = "right", win = win_left })
    end,
    post_case = function()
      package.loaded[LIFECYCLE_MODULE] = nil
      vim.cmd("silent! only!")
      if vim.api.nvim_buf_is_valid(buf_right) then
        vim.api.nvim_buf_delete(buf_right, { force = true })
      end
    end,
  },
})

T["pane_modified_focus"] = MiniTest.new_set()

T["pane_modified_focus"]["should move the cursor to the modified pane when it is in another ordinary window"] = function()
  vim.api.nvim_set_current_win(win_left)
  diff_tab.pane_modified_focus(lifecycle_with_session(), vim.api.nvim_get_current_tabpage())
  eq(vim.api.nvim_get_current_win(), win_right)
end

T["pane_modified_focus"]["should leave the cursor in a float when a float has it"] = function()
  local buf_float = vim.api.nvim_create_buf(false, true)
  local win_float = vim.api.nvim_open_win(buf_float, true, { relative = "editor", row = 1, col = 1, width = 20, height = 2 })
  diff_tab.pane_modified_focus(lifecycle_with_session(), vim.api.nvim_get_current_tabpage())
  eq(vim.api.nvim_get_current_win(), win_float)
  vim.api.nvim_win_close(win_float, true)
end

T["pane_modified_focus"]["should leave the cursor where it is when the modified window is closed or unknown"] = function()
  vim.api.nvim_set_current_win(win_left)
  diff_tab.pane_modified_focus({
    get_session = function()
      return nil
    end,
  }, vim.api.nvim_get_current_tabpage())
  eq(vim.api.nvim_get_current_win(), win_left)

  vim.api.nvim_win_close(win_right, true)
  diff_tab.pane_modified_focus(lifecycle_with_session(), vim.api.nvim_get_current_tabpage())
  eq(vim.api.nvim_get_current_win(), win_left)
end

T["lifecycle"] = MiniTest.new_set()

T["lifecycle"]["should give no lifecycle, session, panel or windows when codediff is not installed"] = function()
  local tab = vim.api.nvim_get_current_tabpage()
  eq(diff_tab.lifecycle(), nil)
  eq(diff_tab.session(tab), nil)
  eq(diff_tab.explorer(tab), nil)
  eq(diff_tab.diff_windows(tab), {})
  eq(select("#", diff_tab.windows(tab)), 2)
  eq({ diff_tab.windows(tab) }, {})
end

T["lifecycle"]["should use get_explorer when codediff has it, even beside get_panel"] = function()
  local panel_old = { kind = "from get_explorer" }
  lifecycle_use({
    get_explorer = function()
      return panel_old
    end,
    get_panel = function()
      return { name = "explorer", view = { kind = "from get_panel" } }
    end,
  })
  eq(diff_tab.explorer(1), panel_old)
end

T["lifecycle"]["should give the side panel's view when it is the explorer and codediff has no get_explorer"] = function()
  local view = { kind = "file panel" }
  lifecycle_use({
    get_panel = function()
      return { name = "explorer", view = view }
    end,
  })
  eq(diff_tab.explorer(1), view)
end

T["lifecycle"]["should give no panel when the side panel is another kind or missing"] = function()
  lifecycle_use({
    get_panel = function()
      return { name = "history", view = { kind = "history" } }
    end,
  })
  eq(diff_tab.explorer(1), nil)
  lifecycle_use({
    get_panel = function()
      return nil
    end,
  })
  eq(diff_tab.explorer(1), nil)
end

T["lifecycle"]["should list only the open diff windows when codediff knows a closed one"] = function()
  local win_closed = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { split = "below", win = win_left })
  vim.api.nvim_win_close(win_closed, true)
  lifecycle_use({
    get_windows = function()
      return win_closed, win_right
    end,
  })
  eq(diff_tab.diff_windows(1), { win_right })
end

T["lifecycle"]["should take the windows from the session when codediff has no get_windows"] = function()
  lifecycle_use({
    get_session = function()
      return { original_win = win_left, modified_win = win_right }
    end,
  })
  eq({ diff_tab.windows(1) }, { win_left, win_right })
  eq(diff_tab.diff_windows(1), { win_left, win_right })
end

T["when_diff_buffer"] = MiniTest.new_set()

---A lifecycle with a session, `buffers()` giving the registered pair and
---the right window as the modified one.
---@param buffers fun(): integer|nil, integer|nil
---@return table
local function lifecycle_registering(buffers)
  return {
    get_session = function()
      return {}
    end,
    get_buffers = buffers,
    get_windows = function()
      return win_left, win_right
    end,
  }
end

T["when_diff_buffer"]["should call at once with polled false when codediff has registered the buffer"] = function()
  lifecycle_use(lifecycle_registering(function()
    return nil, buf_right
  end))
  local polled_seen = "not called"
  diff_tab.when_diff_buffer(1, buf_right, function(polled)
    polled_seen = polled
  end)
  eq(polled_seen, false)
end

T["when_diff_buffer"]["should call later with polled true when the buffer is shown before codediff registers it"] = function()
  local registered = false
  lifecycle_use(lifecycle_registering(function()
    return nil, registered and buf_right or nil
  end))
  local polled_seen = "not called"
  diff_tab.when_diff_buffer(1, buf_right, function(polled)
    polled_seen = polled
  end)
  eq(polled_seen, "not called")
  registered = true
  vim.wait(1000, function()
    return polled_seen ~= "not called"
  end, 5)
  eq(polled_seen, true)
end

T["when_diff_buffer"]["should never call when the buffer is not registered and in no diff window"] = function()
  local buf_elsewhere = vim.api.nvim_create_buf(false, true)
  lifecycle_use(lifecycle_registering(function()
    return nil, nil
  end))
  local calls = 0
  diff_tab.when_diff_buffer(1, buf_elsewhere, function()
    calls = calls + 1
  end)
  vim.wait(150)
  eq(calls, 0)
  vim.api.nvim_buf_delete(buf_elsewhere, { force = true })
end

T["when_diff_buffer"]["should never call when alive says the review is gone"] = function()
  lifecycle_use(lifecycle_registering(function()
    return nil, buf_right
  end))
  local calls = 0
  diff_tab.when_diff_buffer(1, buf_right, function()
    calls = calls + 1
  end, function()
    return false
  end)
  eq(calls, 0)
end

T["when_diff_buffer"]["should never call when the tab has no diff session"] = function()
  lifecycle_use({
    get_session = function()
      return nil
    end,
    get_buffers = function()
      return nil, buf_right
    end,
  })
  local calls = 0
  diff_tab.when_diff_buffer(1, buf_right, function()
    calls = calls + 1
  end)
  eq(calls, 0)
end

T["file_changed"] = MiniTest.new_set()

---Register `buf_right` on both sides under `path` and run file_changed on
---it, with no treesitter parser for any language. Returns the filetypes it
---fired FileType for.
---@param path string
---@return string[]
local function file_changed_run(path)
  lifecycle_use({
    get_session = function()
      return nil
    end,
    get_buffers = function()
      return buf_right, buf_right
    end,
    get_paths = function()
      return path, path
    end,
    get_git_context = function()
      return nil
    end,
  })
  local treesitter_start = vim.treesitter.start
  vim.treesitter.start = function()
    error("no parser")
  end
  local filetypes_fired = {}
  local autocmd = vim.api.nvim_create_autocmd("FileType", {
    callback = function(event)
      table.insert(filetypes_fired, event.match)
    end,
  })
  local ran, run_error = pcall(diff_tab.file_changed, vim.api.nvim_get_current_tabpage())
  vim.api.nvim_del_autocmd(autocmd)
  vim.treesitter.start = treesitter_start
  vim.wait(80) -- the deferred redraw, while the stand-in is there
  diff_tab.session_detach()
  assert(ran, run_error)
  return filetypes_fired
end

T["file_changed"]["should set the filetype once when the same file is set up again"] = function()
  vim.api.nvim_buf_set_name(buf_right, "/nowhere/session.rs")
  eq(file_changed_run("/nowhere/session.rs"), { "rust" })
  eq(file_changed_run("/nowhere/session.rs"), {})
  eq(vim.bo[buf_right].filetype, "rust")
end

T["file_changed"]["should keep the last file's filetype when codediff has the next path but not yet its buffer"] = function()
  vim.api.nvim_buf_set_name(buf_right, "/nowhere/README.md")
  vim.bo[buf_right].filetype = "markdown"
  eq(file_changed_run("/nowhere/session.rs"), {})
  eq(vim.bo[buf_right].filetype, "markdown")
end

T["file_changed"]["should go by codediff's path when the buffer has no name"] = function()
  eq(file_changed_run("/nowhere/session.rs"), { "rust" })
end

T["file_plain"] = MiniTest.new_set()

T["file_plain"]["should give the repository path when the buffer is a named file in the repository"] = function()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, "plugin/fathom.lua")
  eq(diff_tab.file_plain(buf), "plugin/fathom.lua")
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["file_plain"]["should give nil when the buffer has no name, a URL name or a special buftype"] = function()
  local buf = vim.api.nvim_create_buf(true, false)
  eq(diff_tab.file_plain(buf), nil)
  vim.api.nvim_buf_set_name(buf, "codediff:///plugin/fathom.lua")
  eq(diff_tab.file_plain(buf), nil)
  vim.api.nvim_buf_set_name(buf, "plugin/fathom.lua")
  vim.bo[buf].buftype = "help"
  eq(diff_tab.file_plain(buf), nil)
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["file_plain"]["should give nil when the buffer does not exist"] = function()
  eq(diff_tab.file_plain(-1 + 2 ^ 20), nil)
end

return T
