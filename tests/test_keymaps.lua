-- The review-buffer keymaps: what they map by default, and the rule that no
-- default takes over one of Vim's own commands or Neovim's default mappings.
local H = dofile("tests/helpers.lua")
local eq = H.eq

local config = require("fathom.config")
local keymaps = require("fathom.keymaps")
local t = keymaps._test

---Vim's notation in index.txt ("CTRL-W CTRL-B", "d{motion}", "[ CTRL-D") as
---the bytes Neovim matches typed keys against.
---@param command string
---@return string|nil
local function index_command_keys(command)
  command = command:gsub("%b{}", "")
  local parts = {}
  for token in command:gmatch("%S+") do
    local ctrl = token:match("^CTRL%-(.+)$")
    if ctrl then
      token = "<C-" .. ctrl .. ">"
    end
    table.insert(parts, token)
  end
  if #parts == 0 then
    return nil
  end
  local ok, keys = pcall(vim.keycode, table.concat(parts))
  if not ok or keys == "" then
    return nil
  end
  return keys
end

---Every Normal-mode and Visual-mode command (text objects included) listed in
---$VIMRUNTIME/doc/index.txt, as key bytes.
---@return string[]
local function native_commands()
  local path = vim.env.VIMRUNTIME .. "/doc/index.txt"
  local lines = vim.fn.readfile(path)
  local commands = {}
  local in_section = false
  for _, line in ipairs(lines) do
    if line:find("*normal-index*", 1, true) or line:find("*visual-index*", 1, true) then
      in_section = true
    elseif line:find("*operator-pending-index*", 1, true) or line:find("*ex-edit-index*", 1, true) then
      in_section = false
    elseif in_section then
      -- |tag|<Tab>command<Tab>note and action; *tag* for some mouse keys.
      -- "g{char} ... see |g| below" names a prefix whose commands are
      -- listed in their own section, not a command.
      local command, action = line:match("^[|*][^|*]+[|*]%s+([^\t]+)(.*)$")
      local prefix_only = command and command:find("{char}%s*$") and action:find("see |", 1, true)
      local keys = command and not prefix_only and index_command_keys(vim.trim(command))
      if keys then
        table.insert(commands, keys)
      end
    end
  end
  return commands
end

---Neovim's default mappings in Normal and Visual mode, as `nvim --clean`
---has them, keyed by mode. <Plug> mappings are not keys anyone types.
---@return table<string, string[]>
local function builtin_mappings()
  local script = [[
    local out = {}
    for _, mode in ipairs({ "n", "x" }) do
      for _, map in ipairs(vim.api.nvim_get_keymap(mode)) do
        if not map.lhs:find("^<Plug>") then
          table.insert(out, mode .. "\t" .. map.lhs)
        end
      end
    end
    io.stdout:write(table.concat(out, "\n"))
  ]]
  local result = vim.system({ vim.v.progpath, "--clean", "--headless", "-c", "lua " .. script:gsub("\n", " "), "-c", "qa!" }, { text = true }):wait()
  local by_mode = { n = {}, x = {} }
  for _, line in ipairs(vim.split(result.stdout or "", "\n", { trimempty = true })) do
    local mode, lhs = line:match("^(%a)\t(.+)$")
    if mode then
      table.insert(by_mode[mode], vim.keycode(lhs))
    end
  end
  return by_mode
end

---What `keys` (bytes) collides with among `taken`: the same keys, a prefix of
---them (typing them would wait or fire early), or keys that start with them.
---@param keys string
---@param taken string[]
---@return string|nil
local function collision(keys, taken)
  for _, other in ipairs(taken) do
    if keys == other or vim.startswith(other, keys) or vim.startswith(keys, other) then
      return other
    end
  end
  return nil
end

---The keys the default config maps buffer-locally in a review buffer and on
---the file panel, by mode, with the default leader (backslash).
---@return { mode: string, lhs: string, keys: string }[]
local function default_review_maps()
  local leader = vim.g.mapleader
  vim.g.mapleader = nil
  config.setup({})
  local buf = vim.api.nvim_create_buf(false, true)
  local panel = vim.api.nvim_create_buf(false, true)
  t.set_buffer_keymaps(buf)
  t.set_explorer_keymaps({ bufnr = panel })
  local maps = {}
  for _, bufnr in ipairs({ buf, panel }) do
    for _, mode in ipairs({ "n", "x" }) do
      for _, map in ipairs(vim.api.nvim_buf_get_keymap(bufnr, mode)) do
        table.insert(maps, { mode = mode, lhs = map.lhs, keys = vim.keycode(map.lhs) })
      end
    end
  end
  keymaps.clear_keymaps()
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
  t.set_buffer_keymaps(buf)
  local lhs = vim.tbl_map(function(map)
    return map.lhs
  end, vim.api.nvim_buf_get_keymap(buf, "x"))
  eq(vim.tbl_contains(lhs, "\\xa"), true)
  eq(vim.tbl_contains(lhs, "<F5>"), true)
  keymaps.clear_keymaps()
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["config"]["should map nothing for an action when it is set to false"] = function()
  config.setup({ keymaps = { add_comment = false, thread_open = false } })
  local buf = vim.api.nvim_create_buf(false, true)
  t.set_buffer_keymaps(buf)
  local lhs = vim.tbl_map(function(map)
    return map.lhs
  end, vim.api.nvim_buf_get_keymap(buf, "n"))
  eq(vim.tbl_contains(lhs, "\\va"), false)
  eq(vim.tbl_contains(lhs, "\\vt"), false)
  eq(vim.tbl_contains(lhs, "\\vo"), true)
  keymaps.clear_keymaps()
  vim.api.nvim_buf_delete(buf, { force = true })
end

T["config"]["should remove the review keys when the review's keymaps are cleaned up"] = function()
  config.setup({})
  local buf = vim.api.nvim_create_buf(false, true)
  t.set_buffer_keymaps(buf)
  eq(#vim.api.nvim_buf_get_keymap(buf, "n") > 0, true)
  keymaps.cleanup()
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

return T
