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
    if t.title == title and t.kinds[1] == "begin" and t.kinds[#t.kinds] == "end" then return true end
  end
  return false
end

vim.wait(15000, function()
  return ended("Indexing workspace") and ended("Warming up workspace") and ended("Checking project")
end)

for _, title in ipairs({ "Indexing workspace", "Checking project", "Warming up workspace" }) do
  local found
  for _, t in pairs(by_token) do
    if t.title == title then found = t break end
  end
  local ok = found ~= nil and found.kinds[1] == "begin" and found.kinds[#found.kinds] == "end"
  local detail = found and (found.kinds[1] .. " -> " .. found.kinds[#found.kinds] .. " (" .. #found.kinds .. " events)") or "missing"
  H.check("LspProgress " .. title, ok, detail, "$/progress")
end

H.finish()
