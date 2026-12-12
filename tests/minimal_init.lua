-- The test runner's own Neovim (make test, test-e2e, test-live): fathom and
-- mini.test on the runtimepath. Unit tests run in it; e2e tests start child
-- Neovims from tests/e2e/child_init.lua.
local project_dir = vim.fn.getcwd()
vim.opt.runtimepath:prepend(project_dir)
vim.opt.runtimepath:append(project_dir .. "/deps/mini.test")

-- Exports copy to + and *. A register table stands in for the system
-- clipboard, so no test run overwrites what the user copied.
local registers_fake = { ["+"] = {}, ["*"] = {} }
local function register_writer(name)
  return function(lines)
    registers_fake[name] = lines
  end
end
local function register_reader(name)
  return function()
    return registers_fake[name]
  end
end
vim.g.clipboard = {
  name = "test",
  copy = { ["+"] = register_writer("+"), ["*"] = register_writer("*") },
  paste = { ["+"] = register_reader("+"), ["*"] = register_reader("*") },
}

require("mini.test").setup()
