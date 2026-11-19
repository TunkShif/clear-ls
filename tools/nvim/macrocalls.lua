-- Phase 24: macros of the enclosing type in a type body, a body type
-- narrower than the annotation, and hover without a matching declaration.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

local function col(line, needle, shift)
  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1]
  return text:find(needle, 1, true) - 1 + (shift or 0)
end
local function hover(line, needle, shift)
  return H.hover(line - 1, col(line, needle, shift)):sub(1, 90)
end
local function labels(line, needle, shift)
  local r = H.req("textDocument/completion", H.at(line - 1, col(line, needle, shift)))
  local out = {}
  for _, i in ipairs(r and (r.items or r) or {}) do out[i.label] = true end
  return out
end

print("hover namespace (26):  " .. hover(26, "namespace"))
print("hover mixed_in (27):   " .. hover(27, "mixed_in"))
print("hover own (28):        " .. hover(28, "own"))
local def = H.req("textDocument/definition", H.at(25, col(26, "namespace")))
print("definition namespace -> " .. (def and def[1] and ("line " .. (def[1].range.start.line + 1)) or "nil"))
local after = labels(53, "h.storage.", 12)
print("completion h.storage. has rpm: " .. tostring(after["rpm"] == true))
print("hover s.radius (52):   " .. hover(52, "radius = ", 0))
H.finish()
