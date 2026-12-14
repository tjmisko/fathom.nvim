-- What every test file loads with dofile("tests/helpers.lua"): mini.test's
-- equality pair plus truthiness and Lua-pattern (or plain) string matching,
-- with failure messages that print what was seen, and git for fixtures.
local helpers = {}

---Describe a pattern expectation's failure: what was looked for, and in what.
---@param subject any
---@param pattern string
---@return string
local function pattern_failure(subject, pattern)
  return string.format("Looked for %s\nin %s", vim.inspect(pattern), vim.inspect(subject))
end

---Whether `subject` is a string containing `pattern`.
---@param subject any
---@param pattern string
---@param plain boolean|nil true to look for `pattern` literally
---@return boolean
local function string_contains(subject, pattern, plain)
  if type(subject) ~= "string" then
    return false
  end
  return string.find(subject, pattern, 1, plain == true) ~= nil
end

helpers.eq = MiniTest.expect.equality
helpers.neq = MiniTest.expect.no_equality

helpers.expect_truthy = MiniTest.new_expectation("a value other than nil and false", function(subject)
  return subject ~= nil and subject ~= false
end, function(subject)
  return "Got " .. vim.inspect(subject)
end)

---expect_match(subject, pattern, plain): subject is a string with `pattern`
---in it; `plain` turns off Lua pattern magic.
helpers.expect_match = MiniTest.new_expectation("a string containing the pattern", string_contains, pattern_failure)

---expect_no_match(subject, pattern, plain): subject is a string without
---`pattern` in it. A value that is not a string fails both.
helpers.expect_no_match = MiniTest.new_expectation("a string without the pattern", function(subject, pattern, plain)
  return type(subject) == "string" and not string_contains(subject, pattern, plain)
end, pattern_failure)

---Run git in `dir` with a fixed identity and no signing; error with the
---output when it fails.
---@param dir string
---@return string output
function helpers.git(dir, ...)
  local argv = { "git", "-C", dir, "-c", "user.name=fathom-test", "-c", "user.email=test@fathom.invalid", "-c", "commit.gpgsign=false" }
  vim.list_extend(argv, { ... })
  local output = vim.fn.system(argv)
  if vim.v.shell_error == 0 then
    return output
  end
  error(string.format("%s exited %d:\n%s", table.concat(argv, " "), vim.v.shell_error, output))
end

return helpers
