-- The review-buffer keymaps: what they map by default, and the rule that no
-- default takes over one of Vim's own commands or Neovim's default mappings.
local H = dofile("tests/helpers.lua")
local eq = H.eq
local native_keys = dofile("tests/native_keys.lua")
local native_commands, builtin_mappings, collision = native_keys.commands, native_keys.builtin_mappings, native_keys.collision

local config = require("fathom.config")
local keymaps = require("fathom.keymaps")

---The keys the default config maps buffer-locally in a review buffer and on
---the file panel, by mode, with the default leader (backslash).
---@return { mode: string, lhs: string, keys: string }[]
local function default_review_maps()
  local leader = vim.g.mapleader
  vim.g.mapleader = nil
  config.setup({})
  local buf = vim.api.nvim_create_buf(false, true)
  local panel = vim.api.nvim_create_buf(false, true)
  keymaps.buffer_map(buf)
  keymaps.panel_map({ bufnr = panel })
  local maps = {}
  for _, bufnr in ipairs({ buf, panel }) do
    for _, mode in ipairs({ "n", "x" }) do
      for _, map in ipairs(vim.api.nvim_buf_get_keymap(bufnr, mode)) do
        table.insert(maps, { mode = mode, lhs = map.lhs, keys = vim.keycode(map.lhs) })
      end
    end
  end
  keymaps.buffers_clear()
  vim.api.nvim_buf_delete(buf, { force = true })
  vim.api.nvim_buf_delete(panel, { force = true })
  vim.g.mapleader = leader
  return maps
end

local T = MiniTest.new_set({
  hooks = {
    post_case = function()
      config.setup({})
    end,
  },
})

T["native keys"] = MiniTest.new_set()

T["native keys"]["should find ]f, [f, <Tab>, gx and the d operator when parsing index.txt"] = function()
  local natives = native_commands()
  for _, lhs in ipairs({ "]f", "[f", "<Tab>", "<C-i>", "gx", "d", "i", "q", "[<C-d>", "<C-w><C-b>", "iw" }) do
    eq({ lhs, vim.tbl_contains(natives, vim.keycode(lhs)) }, { lhs, true })
  end
end

T["native keys"]["should not list ]n, ]F or the backslash when parsing index.txt"] = function()
  local natives = native_commands()
  for _, lhs in ipairs({ "]n", "[n", "]F", "[F", "\\" }) do
    eq({ lhs, vim.tbl_contains(natives, vim.keycode(lhs)) }, { lhs, false })
  end
end

T["native keys"]["should find ]q, ]b, ]<Space>, gcc and grn when reading Neovim's default mappings"] = function()
  local builtin = builtin_mappings()
  for _, lhs in ipairs({ "]q", "]b", "]a", "]l", "]t", "]<Space>", "gcc", "grn" }) do
    eq({ lhs, vim.tbl_contains(builtin.n, vim.keycode(lhs)) }, { lhs, true })
  end
end

T["native keys"]["should report a collision when a key is a prefix of a native command or starts with one"] = function()
  local natives = native_commands()
  eq(collision(vim.keycode("g"), natives) ~= nil, true) -- would wait before gg
  eq(collision(vim.keycode("dn"), natives) ~= nil, true) -- d is an operator
  eq(collision(vim.keycode("<leader>va"):gsub("<leader>", "\\"), natives), nil)
end

T["native keys"]["should keep text objects and motions but not insert commands when listing what Visual mode has"] = function()
  local natives = native_keys.commands("x")
  for _, lhs in ipairs({ "iw", "gf", "]c", "t", "d", "aw" }) do
    eq({ lhs, vim.tbl_contains(natives, vim.keycode(lhs)) }, { lhs, lhs ~= "gf" })
  end
  eq(vim.tbl_contains(natives, "i"), false)
end

T["defaults"] = MiniTest.new_set()

T["defaults"]["should map every enabled review action when a review buffer is set up"] = function()
  local maps = default_review_maps()
  local mapped = {}
  for _, map in ipairs(maps) do
    mapped[map.mode .. map.keys] = true
  end
  local km = config.defaults.keymaps
  for name, value in pairs(km) do
    if not name:find("^popup_") then
      for _, lhs in ipairs(config.keys(value)) do
        local keys = vim.keycode((lhs:gsub("<leader>", "\\")))
        eq({ name, mapped["n" .. keys] == true }, { name, true })
      end
    end
  end
  eq(mapped["x" .. vim.keycode("\\va")], true)
  eq(mapped["x" .. vim.keycode("\\vm")], true)
end

T["defaults"]["should take no native command when the defaults are mapped"] = function()
  local natives = native_commands()
  for _, map in ipairs(default_review_maps()) do
    local taken = collision(map.keys, natives)
    eq({ map.mode, map.lhs, taken and vim.fn.keytrans(taken) or nil }, { map.mode, map.lhs, nil })
  end
end

T["defaults"]["should take no Neovim default mapping when the defaults are mapped"] = function()
  local builtin = builtin_mappings()
  for _, map in ipairs(default_review_maps()) do
    local taken = collision(map.keys, builtin[map.mode])
    eq({ map.mode, map.lhs, taken and vim.fn.keytrans(taken) or nil }, { map.mode, map.lhs, nil })
  end
end

T["defaults"]["should have no read-only mode or codediff.readonly when not configured"] = function()
  config.setup({})
  eq(config.get().codediff, nil)
  for name in pairs(config.get().keymaps) do
    eq({ name, name:find("readonly") }, { name, nil })
  end
end

T["defaults"]["should use ]n and [n for drafts and threads when not configured"] = function()
  eq(config.defaults.keymaps.next_comment, "]n")
  eq(config.defaults.keymaps.prev_comment, "[n")
end

T["config"] = MiniTest.new_set()

T["config"]["should map every key of a list when an action is given several"] = function()
  config.setup({ keymaps = { add_comment = { "<leader>xa", "<F5>" } } })
  local buf = vim.api.nvim_create_buf(false, true)
  keymaps.buffer_map(buf)
  local lhs = vim.tbl_map(function(map)
    return map.lhs
  end, vim.api.nvim_buf_get_keymap(buf, "x"))
  eq(vim.tbl_contains(lhs, "\\xa"), true)
  eq(vim.tbl_contains(lhs, "<F5>"), true)
  keymaps.buffers_clear()
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["config"]["should map nothing for an action when it is set to false"] = function()
  config.setup({ keymaps = { add_comment = false, thread_open = false } })
  local buf = vim.api.nvim_create_buf(false, true)
  keymaps.buffer_map(buf)
  local lhs = vim.tbl_map(function(map)
    return map.lhs
  end, vim.api.nvim_buf_get_keymap(buf, "n"))
  eq(vim.tbl_contains(lhs, "\\va"), false)
  eq(vim.tbl_contains(lhs, "\\vt"), false)
  eq(vim.tbl_contains(lhs, "\\vo"), true)
  keymaps.buffers_clear()
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["config"]["should remove the review keys when the review's keymaps are cleaned up"] = function()
  config.setup({})
  local buf = vim.api.nvim_create_buf(false, true)
  keymaps.buffer_map(buf)
  eq(#vim.api.nvim_buf_get_keymap(buf, "n") > 0, true)
  keymaps.teardown()
  eq(vim.api.nvim_buf_get_keymap(buf, "n"), {})
  eq(vim.api.nvim_buf_get_keymap(buf, "x"), {})
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["config"]["should give no keys when an option is a number, a table of non-strings or empty"] = function()
  eq(config.keys(5), {})
  eq(config.keys(true), {})
  eq(config.keys({ 1, false, "" }), {})
  eq(config.keys({ "]n", 2 }), { "]n" })
end

T["the buffer's own maps"] = MiniTest.new_set()

---What a key does in Normal mode on `buf`, by its map's description.
local function desc_of(buf, lhs, mode)
  return vim.api.nvim_buf_call(buf, function()
    return vim.fn.maparg(lhs, mode or "n", false, true).desc
  end)
end

T["the buffer's own maps"]["should come back when the review's keys go, however often they were set up"] = function()
  config.setup({})
  local buf = vim.api.nvim_create_buf(false, true)
  local ran = 0
  vim.keymap.set("n", "]n", function()
    ran = ran + 1
  end, { buffer = buf, desc = "mine" })
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("noremap <buffer> <silent> <leader>va :echo 'mine'<CR>")
  end)
  keymaps.buffer_map(buf)
  keymaps.buffer_map(buf)
  eq(desc_of(buf, "]n"), "fathom: Next draft or thread")
  keymaps.teardown()
  eq(desc_of(buf, "]n"), "mine")
  vim.api.nvim_buf_call(buf, function()
    vim.fn.maparg("]n", "n", false, true).callback()
    for _, mode in ipairs({ "n", "x", "o" }) do
      eq(vim.fn.maparg("<leader>va", mode), ":echo 'mine'<CR>")
    end
  end)
  eq(ran, 1)
  eq(#vim.api.nvim_buf_get_keymap(buf, "n"), 2)
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["the buffer's own maps"]["should stay when they were set during the review"] = function()
  config.setup({})
  local buf = vim.api.nvim_create_buf(false, true)
  keymaps.buffer_map(buf)
  vim.keymap.set("n", "]n", "<Nop>", { buffer = buf, desc = "attached late" })
  keymaps.teardown()
  eq(desc_of(buf, "]n"), "attached late")
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["the buffer's own maps"]["should come back when two actions had the same key"] = function()
  config.setup({ keymaps = { next_comment = "]n", next_file = "]n" } })
  local buf = vim.api.nvim_create_buf(false, true)
  vim.keymap.set("n", "]n", "<Nop>", { buffer = buf, desc = "mine" })
  keymaps.buffer_map(buf)
  keymaps.teardown()
  eq(desc_of(buf, "]n"), "mine")
  vim.api.nvim_buf_delete(buf, { force = true })
end

return T
