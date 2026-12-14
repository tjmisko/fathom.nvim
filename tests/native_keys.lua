-- Which keys are Vim's own, read from $VIMRUNTIME/doc/index.txt, and which
-- are Neovim's default mappings: what no map in a review buffer may take.
local native_keys = {}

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

---Every command (text objects included) listed in
---$VIMRUNTIME/doc/index.txt, as key bytes: those of `mode`, or of Normal and
---Visual mode together. Visual mode has its own list, the text objects and
---the Normal mode commands that move the cursor (note 1).
---@param mode "n"|"x"|nil
---@return string[]
function native_keys.commands(mode)
  local path = vim.env.VIMRUNTIME .. "/doc/index.txt"
  local lines = vim.fn.readfile(path)
  local commands = {}
  ---@type "normal"|"objects"|"visual"|nil
  local section = nil
  for _, line in ipairs(lines) do
    if line:find("*normal-index*", 1, true) then
      section = "normal"
    elseif line:find("*objects*", 1, true) then
      section = "objects"
    elseif line:find("*CTRL-W*", 1, true) then
      section = "normal"
    elseif line:find("*visual-index*", 1, true) then
      section = "visual"
    elseif line:find("*operator-pending-index*", 1, true) or line:find("*ex-edit-index*", 1, true) then
      section = nil
    elseif section then
      -- |tag|<Tab>command<Tab>note and action; *tag* for some mouse keys.
      -- "g{char} ... see |g| below" names a prefix whose commands are
      -- listed in their own section, not a command.
      local command, action = line:match("^[|*][^|*]+[|*]%s+([^\t]+)(.*)$")
      local prefix_only = command and command:find("{char}%s*$") and action:find("see |", 1, true)
      local keys = command and not prefix_only and index_command_keys(vim.trim(command))
      local in_mode = mode == nil
        or (mode == "n" and section ~= "visual")
        or (mode == "x" and (section ~= "normal" or (action or ""):find("^%s+1[%s,]") ~= nil))
      if keys and in_mode then
        table.insert(commands, keys)
      end
    end
  end
  return commands
end

---Neovim's default mappings in Normal and Visual mode, as `nvim --clean`
---has them, keyed by mode. <Plug> mappings are not keys anyone types.
---@return table<string, string[]>
function native_keys.builtin_mappings()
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
function native_keys.collision(keys, taken)
  for _, other in ipairs(taken) do
    if keys == other or vim.startswith(other, keys) or vim.startswith(keys, other) then
      return other
    end
  end
  return nil
end

return native_keys
