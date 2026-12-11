-- diff_tab.lua: the codediff tab a review lives in, against a stubbed
-- codediff lifecycle (the unit runner has no codediff).
local H = dofile("tests/helpers.lua")
local eq = H.eq

local diff_tab = require("fathom.diff_tab")

local mod_buf, mod_win, other_win

-- Captured once so post_case can always put the real function back, even if a case
-- fails partway through after stubbing it (all mini.test files share one process).
local original_get_config = vim.api.nvim_win_get_config

local T = MiniTest.new_set({
  hooks = {
    pre_case = function()
      mod_buf = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_buf_set_lines(mod_buf, 0, -1, false, { "new line" })

      other_win = vim.api.nvim_get_current_win()

      vim.cmd("vsplit")
      mod_win = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_buf(mod_win, mod_buf)
    end,
    post_case = function()
      vim.api.nvim_win_get_config = original_get_config

      if vim.api.nvim_buf_is_valid(mod_buf) then
        vim.api.nvim_buf_delete(mod_buf, { force = true })
      end

      while #vim.api.nvim_tabpage_list_wins(0) > 1 do
        vim.cmd("quit")
      end
    end,
  },
})

T["should focus the modified pane when the cursor is in an ordinary window"] = function()
  local tabpage = vim.api.nvim_get_current_tabpage()
  vim.api.nvim_set_current_win(other_win)
  eq(other_win, vim.api.nvim_get_current_win())

  local lifecycle = {
    get_session = function()
      return { modified_win = mod_win }
    end,
  }

  diff_tab.pane_modified_focus(lifecycle, tabpage)

  eq(mod_win, vim.api.nvim_get_current_win())
end

T["should not steal focus from floating windows"] = function()
  local tabpage = vim.api.nvim_get_current_tabpage()
  vim.api.nvim_set_current_win(other_win)

  local lifecycle = {
    get_session = function()
      return { modified_win = mod_win }
    end,
  }

  -- Stub nvim_win_get_config to simulate current window being a float
  vim.api.nvim_win_get_config = function(win)
    if win == vim.api.nvim_get_current_win() then
      return { relative = "cursor", width = 40, height = 5 }
    end
    return original_get_config(win)
  end

  diff_tab.pane_modified_focus(lifecycle, tabpage)

  -- Focus should stay on the current window, not jump to mod_win
  eq(other_win, vim.api.nvim_get_current_win())

  vim.api.nvim_win_get_config = original_get_config
end

---Put a fake codediff lifecycle in place for one case.
---@param lifecycle table
local function lifecycle_stub(lifecycle)
  package.loaded["codediff.ui.lifecycle"] = lifecycle
end

T["lifecycle"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      package.loaded["codediff.ui.lifecycle"] = nil
    end,
  },
})

T["lifecycle"]["should give no session, explorer or windows when codediff is not installed"] = function()
  eq(diff_tab.lifecycle(), nil)
  eq(diff_tab.session(vim.api.nvim_get_current_tabpage()), nil)
  eq(diff_tab.explorer(vim.api.nvim_get_current_tabpage()), nil)
  eq(diff_tab.diff_windows(vim.api.nvim_get_current_tabpage()), {})
  eq({ diff_tab.windows(vim.api.nvim_get_current_tabpage()) }, {})
end

T["lifecycle"]["should find the explorer as the side panel when codediff has no get_explorer"] = function()
  local view = { name = "the view" }
  lifecycle_stub({
    get_panel = function()
      return { name = "explorer", view = view }
    end,
  })
  eq(diff_tab.explorer(1), view)
end

T["lifecycle"]["should give no explorer when the side panel is something else"] = function()
  lifecycle_stub({
    get_panel = function()
      return { name = "history", view = {} }
    end,
  })
  eq(diff_tab.explorer(1), nil)
end

T["lifecycle"]["should prefer get_explorer when codediff has both"] = function()
  local explorer = { name = "old api" }
  lifecycle_stub({
    get_explorer = function()
      return explorer
    end,
    get_panel = function()
      return { name = "explorer", view = {} }
    end,
  })
  eq(diff_tab.explorer(1), explorer)
end

T["lifecycle"]["should leave out closed windows when listing the diff windows"] = function()
  lifecycle_stub({
    get_windows = function()
      return mod_win, 99999
    end,
  })
  eq(diff_tab.diff_windows(1), { mod_win })
end

T["lifecycle"]["should read the windows off the session when codediff has no get_windows"] = function()
  lifecycle_stub({
    get_session = function()
      return { original_win = other_win, modified_win = mod_win }
    end,
  })
  eq(diff_tab.diff_windows(1), { other_win, mod_win })
end

T["when_diff_buffer"] = MiniTest.new_set({
  hooks = {
    post_case = function()
      package.loaded["codediff.ui.lifecycle"] = nil
    end,
  },
})

T["when_diff_buffer"]["should call at once and say it did not wait when the buffer is registered"] = function()
  lifecycle_stub({
    get_session = function()
      return {}
    end,
    get_buffers = function()
      return nil, mod_buf
    end,
  })
  local polled = nil
  diff_tab.when_diff_buffer(1, mod_buf, function(waited)
    polled = waited
  end)
  eq(polled, false)
end

T["when_diff_buffer"]["should wait and say so when the buffer shows before codediff registers it"] = function()
  local registered = false
  lifecycle_stub({
    get_session = function()
      return {}
    end,
    get_buffers = function()
      return nil, registered and mod_buf or nil
    end,
    get_windows = function()
      return nil, mod_win
    end,
  })
  local polled = nil
  diff_tab.when_diff_buffer(1, mod_buf, function(waited)
    polled = waited
  end)
  eq(polled, nil)
  registered = true
  vim.wait(1000, function()
    return polled ~= nil
  end, 10)
  eq(polled, true)
end

T["when_diff_buffer"]["should never call when the buffer is in no diff window"] = function()
  lifecycle_stub({
    get_session = function()
      return {}
    end,
    get_buffers = function()
      return nil, nil
    end,
    get_windows = function()
      return nil, nil
    end,
  })
  local called = false
  diff_tab.when_diff_buffer(1, mod_buf, function()
    called = true
  end)
  vim.wait(100)
  eq(called, false)
end

T["when_diff_buffer"]["should never call when alive says the wait is over"] = function()
  lifecycle_stub({
    get_session = function()
      return {}
    end,
    get_buffers = function()
      return nil, mod_buf
    end,
  })
  local called = false
  diff_tab.when_diff_buffer(1, mod_buf, function()
    called = true
  end, function()
    return false
  end)
  eq(called, false)
end

T["file_plain"] = MiniTest.new_set()

T["file_plain"]["should refuse a buffer with no name, a URL name or a special buftype"] = function()
  local buf = vim.api.nvim_create_buf(true, false)
  eq(diff_tab.file_plain(buf), nil)
  vim.api.nvim_buf_set_name(buf, "fathom://comment/x")
  eq(diff_tab.file_plain(buf), nil)
  vim.api.nvim_buf_set_name(buf, "lua/fathom/repo.lua")
  eq(diff_tab.file_plain(buf), "lua/fathom/repo.lua")
  vim.bo[buf].buftype = "nofile"
  eq(diff_tab.file_plain(buf), nil)
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["file_plain"]["should give nil when the buffer is not valid"] = function()
  eq(diff_tab.file_plain(99999), nil)
end

return T
