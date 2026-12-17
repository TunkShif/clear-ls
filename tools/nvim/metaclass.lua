-- Inherited extend ClassMethods, synthetic macro reopenings, explicit
-- non-self def receivers, class-level ivar/cvar initializers, and
-- parameter defaults.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

-- 1. Macro-reopened class: single definition, clean hover, rename allowed.
local s_defs = H.req("textDocument/definition", H.at(47, 7)) -- `Session` in `Session.all`
print("definition Session count: " .. #(s_defs or {}))
print("hover Session: " .. H.hover(47, 7))
local prep = H.req("textDocument/prepareRename", H.at(28, 6)) -- `class Session`
print("prepareRename Session: " .. (prep and (prep.placeholder or prep.message) or "nil"))

-- 2. Inherited extend ClassMethods (class-body call + external call + completion).
print("hover db_table: " .. H.hover(29, 2))
local db_defs = H.req("textDocument/definition", H.at(29, 2))
print("definition db_table: " .. (db_defs and db_defs[1] and (db_defs[1].range.start.line + 1) or "nil"))
print("hover res (Session.all): " .. H.hover(47, 0))
local comp = H.req("textDocument/completion", H.at(47, 14)) -- after `Session.`
local has_all = false
for _, item in ipairs((comp and comp.items) or {}) do
  if item.label == "all" then has_all = true end
end
print("completion Session. has all: " .. tostring(has_all))

-- 3. Explicit non-self receiver `def Registry.lookup`.
print("hover reg (Registry.lookup): " .. H.hover(48, 0))
local reg_defs = H.req("textDocument/definition", H.at(48, 15))
print("definition Registry.lookup: " .. (reg_defs and reg_defs[1] and (reg_defs[1].range.start.line + 1) or "nil"))

-- 4. Class-level ivar/cvar initializers and parameter defaults.
print("hover c (@count): " .. H.hover(34, 4))
print("hover t (@@tag): " .. H.hover(35, 4))
print("hover default param lookup: " .. H.hover(33, 37))
local def_lookup = H.req("textDocument/definition", H.at(33, 37)) -- `lookup` in default param
print("definition default param lookup: " .. (def_lookup and def_lookup[1] and (def_lookup[1].range.start.line + 1) or "nil"))

H.finish()
