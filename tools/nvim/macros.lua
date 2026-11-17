-- Phase 21: plain `{% if %}` branches are code (body and declaration level).
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

-- 0-based column of *needle* on 1-based *line* (+ *shift*).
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

print("hover label (14, active): " .. hover(14, "label"))
print("hover upcase (14):        " .. hover(14, "upcase"))
print("hover abs (15):           " .. hover(15, "abs"))
local def = H.req("textDocument/definition", H.at(14, col(15, "abs")))
print("definition abs -> " .. (def and def[1] and ("line " .. (def[1].range.start.line + 1)) or "nil"))
print("hover @size (15):         " .. hover(15, "@size"))
print("completion label. has size: " .. tostring(labels(15, "label.size", 6)["size"] == true))
print("hover wide (11, inactive): " .. hover(11, "wide"))
print("hover name (21, decl):    " .. hover(21, "name"))
print("hover capitalize (22):    " .. hover(22, "capitalize"))
print("hover v (27):             " .. hover(27, "v"))
print("hover n (28):             " .. hover(28, "n"))
local hl = H.req("textDocument/documentHighlight", H.at(13, col(14, "label")))
local lines = {}
for _, h in ipairs(hl or {}) do lines[#lines + 1] = h.range.start.line + 1 end
print("highlight label: " .. table.concat(lines, " "))
H.finish()
