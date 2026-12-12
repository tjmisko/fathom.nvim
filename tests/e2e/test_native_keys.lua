-- Vim's own keys in a review: codediff maps several of them (q, t, gf, ...)
-- in its diff tabs, and none of those maps may be in a review's.
local helpers = dofile("tests/helpers.lua")
local native_keys = dofile("tests/native_keys.lua")
local eq, expect_match, expect_no_match = helpers.eq, helpers.expect_match, helpers.expect_no_match
local child = MiniTest.new_child_neovim()
local E = dofile("tests/e2e/helpers.lua")(child)

-- Plain text: a ftplugin of the file's own maps no keys on it.
local FILE_FIRST, FILE_SECOND = "first.txt", "second.txt"

-- codediff's maps that do what Vim's diff mode does with the same keys.
local KEYS_OF_DIFF_MODE = { ["]c"] = true, ["[c"] = true, ["do"] = true, ["dp"] = true }

---The buffer-local maps on the review's two diff buffers, as
---{ mode, lhs, desc }.
local DIFF_BUFFER_MAPS = [[(function()
  local maps = {}
  for _, buf in pairs({ require("codediff.ui.lifecycle").get_buffers(vim.api.nvim_get_current_tabpage()) }) do
    for _, mode in ipairs({ "n", "x" }) do
      for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
        table.insert(maps, { mode = mode, lhs = map.lhs, desc = map.desc or "" })
      end
    end
  end
  return maps
end)()]]

---The description of the current buffer's own Normal mode map for `lhs`, ""
---when it has none.
---@param lhs string
---@return string expression
local function map_desc(lhs)
  return string.format([[(function()
    local map = vim.fn.maparg(%q, "n", false, true)
    return map.buffer == 1 and map.desc or ""
  end)()]], lhs)
end

---Nothing on the diff buffers takes a command of its mode or one of
---Neovim's default mappings, and codediff's other maps are there.
local function expect_native_keys_free()
  local taken = { n = native_keys.commands("n"), x = native_keys.commands("x") }
  local builtin = native_keys.builtin_mappings()
  local maps = child.lua_get(DIFF_BUFFER_MAPS)
  local mapped = {}
  for _, map in ipairs(maps) do
    mapped[map.lhs] = true
    if not KEYS_OF_DIFF_MODE[map.lhs] then
      local keys = vim.keycode(map.lhs)
      local native = native_keys.collision(keys, taken[map.mode]) or native_keys.collision(keys, builtin[map.mode])
      eq({ map.mode, map.lhs, map.desc, native and vim.fn.keytrans(native) }, { map.mode, map.lhs, map.desc, nil })
    end
  end
  for _, lhs in ipairs({ "]c", "[c", "\\b", "\\hs", "\\va" }) do
    eq({ lhs, mapped[lhs] }, { lhs, true })
  end
end

local function review_open()
  child.cmd("Fathom open")
  E.wait_ready(FILE_FIRST)
end

local T = E.suite({
  start = function()
    return E.repo_with_changes({
      [FILE_FIRST] = { "alpha beta gamma", "two", "three" },
      [FILE_SECOND] = { "delta", "two", "three" },
    }, {
      [FILE_FIRST] = { "alpha beta gamma", "two, edited", "three" },
      [FILE_SECOND] = { "delta", "two, edited", "three" },
    })
  end,
})

T["should have no map over a native key in either diff buffer when the review opens"] = function()
  review_open()
  expect_native_keys_free()
  eq(child.lua_get("#" .. DIFF_BUFFER_MAPS .. " > 0"), true)
end

T["should have no map over a native key when codediff maps its keys again for another file"] = function()
  review_open()
  child.type_keys("]F")
  E.wait_ready(FILE_SECOND)
  expect_native_keys_free()
  child.type_keys("[F")
  E.wait_ready(FILE_FIRST)
  expect_native_keys_free()
end

T["should have no map over a native key when the layout is toggled and back"] = function()
  review_open()
  for _, layout in ipairs({ "inline", "side-by-side" }) do
    child.lua([[require("codediff.ui.view").toggle_layout(vim.api.nvim_get_current_tabpage())]])
    E.wait_for(string.format([[require("codediff.ui.lifecycle").get_session(vim.api.nvim_get_current_tabpage()).layout == %q]], layout), "the " .. layout .. " layout")
    E.wait_ready(FILE_FIRST)
    vim.uv.sleep(300) -- fathom's deferred setup
    expect_native_keys_free()
  end
end

T["should have no map over a native key when the review's tab is left and entered again"] = function()
  review_open()
  child.cmd("tabnew")
  child.cmd("tabprevious")
  vim.uv.sleep(300) -- the deferred TabEnter work
  E.wait_ready(FILE_FIRST)
  expect_native_keys_free()
end

T["should do what Vim does when q, t, -, gcc and g?? are pressed in the diff"] = function()
  review_open()
  child.type_keys("gg0", "tb")
  eq(child.api.nvim_win_get_cursor(0), { 1, 5 })
  child.type_keys("3G", "-")
  eq(child.api.nvim_win_get_cursor(0)[1], 2)
  child.type_keys("g??")
  eq(child.api.nvim_get_current_line(), "gjb, rqvgrq")
  child.bo.commentstring = "# %s"
  child.type_keys("gcc")
  eq(child.api.nvim_get_current_line(), "# gjb, rqvgrq")
  child.type_keys("qa")
  eq(child.fn.reg_recording(), "a")
  child.type_keys("q")
  eq(child.fn.reg_recording(), "")
  eq(child.lua_get([[require("fathom.review_local").session ~= nil]]), true)
end

T["should leave q and t to Vim and keep the list's own keys when the file panel has the cursor"] = function()
  review_open()
  child.lua([[vim.api.nvim_set_current_win(require("fathom.diff_tab").explorer(vim.api.nvim_get_current_tabpage()).winid)]])
  eq(child.lua_get(map_desc("q")), "")
  eq(child.lua_get(map_desc("t")), "")
  eq(child.lua_get(map_desc("<CR>")), "Select/toggle entry")
end

T["should keep codediff's q and t when :CodeDiff opens a tab of its own beside a review"] = function()
  review_open()
  child.cmd("tabnew " .. FILE_SECOND)
  child.cmd("CodeDiff file HEAD")
  E.wait_for(map_desc("q") .. [[ == "Close codediff tab"]], "codediff's own tab")
  vim.uv.sleep(400) -- fathom attaches to it too
  eq(child.lua_get(map_desc("q")), "Close codediff tab")
  eq(child.lua_get(map_desc("t")), "Toggle diff layout")
  local tabs_open = child.fn.tabpagenr("$")
  child.type_keys("q")
  E.wait_for([[vim.fn.tabpagenr("$") == ]] .. tabs_open - 1, "codediff's tab closed")
end

T["should keep a codediff action when its config gives it a key that is not Vim's"] = function()
  child.lua([[require("codediff").setup({ keymaps = { view = { quit = { "q", "<leader>x" }, next_file = "<leader>j" } } })]])
  review_open()
  expect_native_keys_free()
  eq(child.lua_get(map_desc("\\x")), "Close codediff tab")
  child.type_keys("\\j")
  E.wait_ready(FILE_SECOND)
  expect_native_keys_free()
  eq(child.lua_get(map_desc("\\x")), "Close codediff tab")
end

T["should list only the codediff keys that work when the key list is opened in a review"] = function()
  local HELP = [[table.concat(require("fathom.ui.help").lines(), "\n")]]
  review_open()
  expect_no_match(child.lua_get(HELP), "codediff", true)
  child.lua([[require("codediff.config").options.keymaps.view.toggle_layout = "<leader>i"]])
  expect_match(child.lua_get(HELP), "<leader>i +Toggle the layout %(codediff%)")
end

return T
