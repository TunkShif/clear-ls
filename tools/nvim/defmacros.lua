-- Inline def-body macro expansion (#60): hover and completion on `@type`-based
-- extended class methods and stdlib Tuple/NamedTuple `T` methods.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

local function col(line, needle, shift)
  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1]
  return text:find(needle, 1, true) - 1 + (shift or 0)
end
local function hover(line, needle, shift)
  return H.hover(line - 1, col(line, needle, shift)):sub(1, 90)
end

local hu = hover(49, "u = User")
local hm = hover(51, "m = tup")
local hh = hover(53, "h = nt")
print("hover u (49): " .. hu)
print("hover m (51): " .. hm)
print("hover h (53): " .. hh)
assert(hu:find("u : User?", 1, true), "expected u : User?, got: " .. hu)
assert(hm:find("m : Tuple(String, String)", 1, true), "expected m : Tuple(String, String), got: " .. hm)
assert(hh:find("h : Hash(Symbol, Int32 | String)", 1, true), "expected h : Hash(Symbol, Int32 | String), got: " .. hh)
H.finish()
