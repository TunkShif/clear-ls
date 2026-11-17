-- Phase 22: constant hover, compiler constants, generic class methods,
-- named args to @ivar params, doc directives.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

-- Hover at the first *needle* on 1-based *line*: the code block's first
-- line and the start of the text after it.
local function hover(line, needle)
  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1]
  return H.hover(line - 1, text:find(needle, 1, true) - 1):sub(1, 110)
end

print("hover ARGV (6):         " .. hover(6, "ARGV"))
print("hover STDIN (7):        " .. hover(7, "STDIN"))
print("hover PROGRAM_NAME (8): " .. hover(8, "PROGRAM_NAME"))
print("hover ARGC_UNSAFE (9):  " .. hover(9, "ARGC_UNSAFE"))
print("hover VERSION (10):     " .. hover(10, "VERSION"))
print("hover args (6):         " .. hover(6, "args"))
print("hover words (11):       " .. hover(11, "words"))
print("hover box (12):         " .. hover(12, "box"))
print("hover sprintf (13):     " .. hover(13, "sprintf"))
print("hover sprintf (14):     " .. hover(14, "sprintf"))
H.finish()
