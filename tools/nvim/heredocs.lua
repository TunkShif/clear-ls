-- Heredoc collection typing and interpolation hover/definition.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

local function hover(line, needle)
  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1]
  return H.hover(line - 1, text:find(needle, 1, true) - 1)
end

local function fail(msg)
  H.client:stop()
  vim.wait(2000, function() return H.client:is_stopped() end)
  io.stderr:write(msg .. "\n")
  vim.cmd("cq!")
end

local function assert_contains(label, actual, expected)
  print(label .. ": " .. actual)
  if not actual:find(expected, 1, true) then
    fail(label .. " expected " .. expected .. ", got: " .. actual)
  end
end

assert_contains("hover SINGLE", hover(1, "SINGLE"), "SINGLE : Hash(String, String)")
assert_contains("hover MULTI", hover(8, "MULTI"), "MULTI : Hash(String, String)")
assert_contains("hover ARR", hover(17, "ARR"), "ARR : Array(String)")
assert_contains("hover msg", hover(29, "msg"), "msg : String")
assert_contains("hover interpolated count", hover(25, "count.abs"), "count : Int32")

local line25 = vim.api.nvim_buf_get_lines(0, 24, 25, false)[1]
local defs = H.req("textDocument/definition", H.at(24, line25:find("count.abs", 1, true) - 1))
local def_line = defs and defs[1] and (defs[1].range.start.line + 1) or -1
print("definition interpolated count: line " .. def_line)
if def_line ~= 23 then
  fail("expected count definition on line 23, got " .. def_line)
end

H.finish()
