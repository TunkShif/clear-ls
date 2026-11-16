-- Phase 20: stdlib compiler facts, enum predicates, forward_missing_to.
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")
local req, hover, ms = H.req, H.hover, H.elapsed
local function labels(line, col)
  local r = req("textDocument/completion", H.at(line, col))
  local items = r and (r.items or r) or {}
  local set = {}
  for _, i in ipairs(items) do set[i.label] = true end
  return set
end

-- Without any check: enum predicates are items, forwarding is from source.
print("hover c before check: " .. hover(16, 0))
print("hover red? before check: " .. hover(16, 16))
print("completion Color::Red. has red?: " .. tostring(labels(16, 15)["red?"] == true))
print("hover d (forward_missing_to): " .. hover(17, 0))
local def = req("textDocument/definition", H.at(17, 22))
print("definition upcase -> " .. (def and def[1] and vim.uri_to_fname(def[1].uri):match("[^/]+$") or "nil"))
print("hover a before check: " .. hover(14, 0))

-- After the first check, the stdlib export runs in the background.
vim.wait(90000, function() return hover(14, 0):find("a : Int8", 1, true) ~= nil end, 500)
print(("[%.0fms] hover a after export: %s"):format(ms(), hover(14, 0)))
print("hover to_i8: " .. hover(14, 16))
print("hover b: " .. hover(15, 0))
print("hover e: " .. hover(18, 0))
print("completion HTTP::Client. has get: " .. tostring(labels(18, 17)["get"] == true))
local f = io.open(H.log)
local log = f and f:read("*a") or ""
if f then f:close() end
print("log: " .. (log:match("stdlib facts: [^\n]*") or "no stdlib facts line"))
H.finish()
