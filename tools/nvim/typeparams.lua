-- Type-parameter highlights, references, prepareRename, and rename.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/box.cr")

-- Line 0: `class Holder(T)` -> T at col 13
local hl = H.req("textDocument/documentHighlight", H.at(0, 13))
local hl_lines = {}
for _, item in ipairs(hl or {}) do
  table.insert(hl_lines, (item.range.start.line + 1) .. ":" .. (item.range.start.character + 1))
end
table.sort(hl_lines)
print("highlights T: " .. table.concat(hl_lines, " "))

local refs = H.req("textDocument/references", {
  textDocument = H.td(),
  position = { line = 6, character = 12 }, -- `def get : T`
  context = { includeDeclaration = true },
})
local ref_lines = {}
for _, loc in ipairs(refs or {}) do
  table.insert(ref_lines, (loc.range.start.line + 1) .. ":" .. (loc.range.start.character + 1))
end
table.sort(ref_lines)
print("references T: " .. table.concat(ref_lines, " "))

local prep = H.req("textDocument/prepareRename", H.at(6, 12))
print("prepareRename T: " .. (prep and (prep.placeholder or prep.message) or "nil"))

local edit = H.req("textDocument/rename", {
  textDocument = H.td(),
  position = { line = 0, character = 13 },
  newName = "Elem",
})
local count = 0
for _, edits in pairs((edit and edit.changes) or {}) do
  count = count + #edits
end
print("rename T -> Elem edits: " .. count)

-- Free var U in `def map(& : T -> U) : Holder(U) forall U` (line 10, col 19)
local u_refs = H.req("textDocument/references", {
  textDocument = H.td(),
  position = { line = 10, character = 19 },
  context = { includeDeclaration = true },
})
print("references U: " .. #(u_refs or {}))

print("hover n: " .. H.hover(16, 0))
H.finish()
