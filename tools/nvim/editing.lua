-- Completion as Neovim's built-in client applies it (vim.lsp.completion),
-- snippet expansion (vim.snippet), and WorkspaceEdit application (rename,
-- refactor code action).
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/demo.cr")
vim.lsp.completion.enable(true, H.client.id, 0)
local last = vim.api.nvim_buf_line_count(0) - 1

local function accept(text, label)
  vim.api.nvim_buf_set_lines(0, last, last + 1, false, { text })
  vim.wait(300) -- didChange debounce
  local resp = H.req("textDocument/completion", { textDocument = H.td(), position = { line = last, character = #text } })
  local col = #text
  local start = col
  while start > 0 and text:sub(start, start):match("[%w_?!@]") do start = start - 1 end
  local matches, server_start = vim.lsp.completion._convert_results(text, last, col, H.client.id, start, nil, resp, "utf-16")
  local idx
  for i, m in ipairs(matches) do if m.abbr == label then idx = i break end end
  if not idx then
    local labels = {} for i, m in ipairs(matches) do if i <= 8 then labels[#labels + 1] = m.abbr end end
    return ("(no %s; menu: %s)"):format(label, table.concat(labels, " "))
  end
  local m = matches[idx]
  local from = server_start or start
  local item = m.user_data.nvim.lsp.completion_item
  if item.insertTextFormat == 2 then
    vim.api.nvim_buf_set_lines(0, last, last + 1, false, { text:sub(1, from) })
    vim.api.nvim_win_set_cursor(0, { last + 1, from })
    vim.cmd("startinsert!")
    vim.snippet.expand(item.textEdit and item.textEdit.newText or item.insertText)
    local cur = vim.api.nvim_win_get_cursor(0)
    vim.snippet.stop()
    vim.cmd("stopinsert")
    local line = vim.api.nvim_buf_get_lines(0, last, last + 1, false)[1]
    return line .. ("  [cursor at col %d]"):format(cur[2])
  end
  local line = text:sub(1, from) .. m.word
  vim.api.nvim_buf_set_lines(0, last, last + 1, false, { line })
  return vim.api.nvim_buf_get_lines(0, last, last + 1, false)[1]
end

for _, c in ipairs({
  { "item.nam", "name", "item.name" },
  { "item.nam", "name=", "item.name = " },
  { "items.each &.nam", "name=", "items.each &.name = " },
  { "item.", "+", "item + " },
  { "item.na", "name", "item.name" },
  { "pu", "puts", "puts" },
  { "items.ma", "map", "items.map { |x|  }  [cursor at col 13]" },
  { "items.selec", "select", "items.select" },
}) do
  H.check_eq("accept " .. c[1] .. " -> " .. c[2], accept(c[1], c[2]), c[3], "textDocument/completion")
end

-- References and rename applied via vim.lsp.util.apply_workspace_edit
local function locs(r)
  local o = {}
  for _, l in ipairs(r or {}) do o[#o + 1] = (l.range.start.line + 1) .. ":" .. l.range.start.character end
  table.sort(o)
  return table.concat(o, " ")
end
local refs = locs(H.req("textDocument/references", { textDocument = H.td(), position = { line = 16, character = 6 }, context = { includeDeclaration = true } }))
H.check_eq("references setter name", refs, "17:5 19:24 20:10 4:11", "textDocument/references")

local edit = H.req("textDocument/rename", { textDocument = H.td(), position = { line = 16, character = 6 }, newName = "title" })
vim.lsp.util.apply_workspace_edit(edit, "utf-16")
vim.wait(400)
local renamed = table.concat(vim.api.nvim_buf_get_lines(0, 3, 4, false), "") .. " | " ..
  table.concat(vim.api.nvim_buf_get_lines(0, 16, 17, false), "") .. " | " ..
  table.concat(vim.api.nvim_buf_get_lines(0, 18, 19, false), "")
H.check_contains("apply_workspace_edit rename", renamed, 'property title = "foo"', "textDocument/rename")
H.check_contains("rename updates setter use", renamed, 'item.title = "bar"', "textDocument/rename")

-- Alias preserved in inlay hint
local hints = H.req("textDocument/inlayHint", { textDocument = H.td(), range = { start = { line = 0, character = 0 }, ["end"] = { line = 30, character = 0 } } })
local hs = {} for _, h in ipairs(hints or {}) do hs[#hs + 1] = (h.position.line + 1) .. h.label end
H.check_contains("inlay hint preserves alias Names", table.concat(hs, "  "), "18: Names", "textDocument/inlayHint")

-- Refactor code action applied via vim.lsp.util.apply_workspace_edit
vim.wait(400)
local acts = H.req("textDocument/codeAction", { textDocument = H.td(), range = { start = { line = 18, character = 20 }, ["end"] = { line = 18, character = 20 } }, context = { diagnostics = {}, only = { "refactor" } } })
local a = acts and acts[1]
if a and a.edit then
  vim.lsp.util.apply_workspace_edit(a.edit, "utf-16")
  local block_out = table.concat(vim.api.nvim_buf_get_lines(0, 18, 21, false), " / ")
  H.check_contains("apply_workspace_edit block refactor", block_out, "items.each do |i|", "textDocument/codeAction")
else
  H.check("apply_workspace_edit block refactor", false, "no refactor action returned", "textDocument/codeAction")
end

-- Bare self / `with x yield` block completion
local base_end = vim.api.nvim_buf_line_count(0)
vim.api.nvim_buf_set_lines(0, base_end, base_end, false, {
  "class Page",
  "  def div(**attrs, &) : Nil; yield; end",
  "  def div(**attrs) : Nil; end",
  "  def wrap(&) : Nil; yield; end",
  "  def self.build(&) : Nil; with new yield; end",
  "end",
  "Page.build do",
  "  ",
  "end",
})
last = base_end + 7
for _, c in ipairs({
  { "  wra", "wrap", "  wrap {  }  [cursor at col 9]" },
  { "  di", "div", "  div" },
  { "  di", "div { … }", "  div {  }  [cursor at col 8]" },
}) do
  H.check_eq("with-yield accept " .. c[2], accept(c[1], c[2]), c[3], "textDocument/completion")
end

H.finish()
