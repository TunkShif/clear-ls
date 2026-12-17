-- Work-done progress: verifies real Neovim receives `LspProgress` events
-- (begin/report/end) for initial indexing, background warm-up, and compiler
-- checks without protocol errors.
local events = {}
local by_token = {}

vim.api.nvim_create_autocmd("LspProgress", {
  callback = function(ev)
    local p = ev.data and ev.data.params
    if not p or not p.value then return end
    local tok = tostring(p.token)
    local v = p.value
    by_token[tok] = by_token[tok] or { title = nil, kinds = {}, messages = {}, pcts = {} }
    local t = by_token[tok]
    if v.title then t.title = v.title end
    table.insert(t.kinds, v.kind)
    if v.message then table.insert(t.messages, v.message) end
    if v.percentage then table.insert(t.pcts, v.percentage) end
    table.insert(events, { token = tok, kind = v.kind, title = v.title, message = v.message, percentage = v.percentage })
  end,
})

local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/app.cr")

local function ended(title)
  for _, t in pairs(by_token) do
    if t.title == title and t.kinds[#t.kinds] == "end" then return true end
  end
  return false
end

vim.wait(15000, function()
  return ended("Indexing workspace") and ended("Warming up workspace") and ended("Checking project")
end)

local order = {}
for _, e in ipairs(events) do
  if e.kind == "begin" then table.insert(order, e.token) end
end

for _, tok in ipairs(order) do
  local t = by_token[tok]
  local first, last = t.kinds[1] or "?", t.kinds[#t.kinds] or "?"
  local msg = #t.messages > 0 and (" msgs=[" .. table.concat(t.messages, ", ") .. "]") or ""
  local pct = #t.pcts > 0 and (" pct=" .. t.pcts[1] .. ".." .. t.pcts[#t.pcts]) or ""
  print(("%-24s %s -> %s (%d events)%s%s"):format(t.title or tok, first, last, #t.kinds, pct, msg))
end

H.finish()
