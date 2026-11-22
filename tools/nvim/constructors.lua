-- Phase 23: constructors, ivar declaration hints, macro hover,
-- generated-by notes.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

-- Hover at the first *needle* (+ *shift*) on 1-based *line*.
local function hover(line, needle, shift)
  local text = vim.api.nvim_buf_get_lines(0, line - 1, line, false)[1]
  return H.hover(line - 1, text:find(needle, 1, true) - 1 + (shift or 0)):sub(1, 110)
end

print("hover b (26):           " .. hover(26, "b ="))
print("hover A.new (27):       " .. hover(27, "new"))
print("hover name decl (21):   " .. hover(21, "name"))
print("hover property (21):    " .. hover(21, "property"))
print("hover foo.name (29):    " .. hover(29, "name"))
print("hover allocate (31):    " .. hover(31, "allocate"))
print("hover al (31):          " .. hover(31, "al ="))
print("hover @made decl (34):  " .. hover(34, "@made"))
print("hover @made use (37):   " .. hover(37, "@made"))

local hints = H.req("textDocument/inlayHint", { textDocument = H.td(), range = { start = { line = 19, character = 0 }, ["end"] = { line = 24, character = 0 } } })
local labels = {}
for _, h in ipairs(hints or {}) do
  local l = type(h.label) == "string" and h.label or h.label[1].value
  table.insert(labels, (h.position.line + 1) .. ":" .. h.position.character .. l)
end
print("ivar hints (20-24):     " .. table.concat(labels, ", "))

local sig = H.req("textDocument/signatureHelp", H.at(29, 6))
local sigs = {}
for _, s in ipairs(sig and sig.signatures or {}) do table.insert(sigs, s.label) end
print("signature A.new( (30):  " .. table.concat(sigs, " | "))

local items = H.req("textDocument/completion", H.at(29, 4))
for _, i in ipairs(items and (items.items or items) or {}) do
  if i.label == "new" then print("completion A.new (30):  " .. (i.detail or "")) end
end
H.finish()
