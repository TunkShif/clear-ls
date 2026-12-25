-- Type definition and declaration through vim.lsp.buf, and range/full
-- formatting through vim.lsp.buf.format (no conform).
local H = dofile(os.getenv("CLEAR_LS_ROOT") .. "/tools/nvim/common.lua").start("src/demo.cr")
local caps = H.client.server_capabilities
H.check("caps typeDefinition/declaration/rangeFmt",
  caps.typeDefinitionProvider ~= nil and caps.declarationProvider ~= nil and caps.documentRangeFormattingProvider ~= nil,
  ("typeDef=%s decl=%s rangeFmt=%s"):format(tostring(caps.typeDefinitionProvider), tostring(caps.declarationProvider), tostring(caps.documentRangeFormattingProvider)),
  "initialize")

local function jump(fn, line, col)
  vim.fn.setqflist({})
  vim.api.nvim_win_set_cursor(0, { line, col })
  fn({ on_list = function(o) vim.fn.setqflist({}, " ", o) end })
  vim.wait(3000, function() return #vim.fn.getqflist() > 0 end)
  local out = {}
  for _, it in ipairs(vim.fn.getqflist()) do
    out[#out + 1] = ("%s:%d"):format(vim.fn.bufname(it.bufnr):match("[^/]+$"), it.lnum)
  end
  return #out > 0 and table.concat(out, ", ") or "(none)"
end

H.check_eq("vim.lsp.buf.type_definition p", jump(vim.lsp.buf.type_definition, 14, 0), "demo.cr:1", "textDocument/typeDefinition")
local maybe = jump(vim.lsp.buf.type_definition, 15, 0)
H.check("vim.lsp.buf.type_definition maybe", maybe:find("demo.cr:1", 1, true) ~= nil and maybe:find("nil.cr:", 1, true) ~= nil, maybe, "textDocument/typeDefinition")
H.check_contains("vim.lsp.buf.type_definition label", jump(vim.lsp.buf.type_definition, 16, 0), "string.cr:", "textDocument/typeDefinition")
H.check_eq("vim.lsp.buf.declaration find", jump(vim.lsp.buf.declaration, 15, 8), "demo.cr:10", "textDocument/declaration")

-- Linewise visual selection of `x   =   1` only (line 20).
local before = vim.api.nvim_buf_get_lines(0, 0, -1, false)
vim.api.nvim_win_set_cursor(0, { 20, 0 })
vim.cmd("normal! V")
vim.lsp.buf.format({ range = { start = { 20, 0 }, ["end"] = { 20, 0 } }, async = false })
vim.cmd("normal! \27")
local after = vim.api.nvim_buf_get_lines(0, 0, -1, false)
H.check_eq("range format formats line 20", after[20], "    x = 1", "textDocument/rangeFormatting")
H.check_eq("range format leaves def b untouched", after[24], "  def b( y )", "textDocument/rangeFormatting")

vim.lsp.buf.format({ async = false })
H.check_eq("whole format fixes def b", vim.api.nvim_buf_get_lines(0, 23, 24, false)[1], "  def b(y)", "textDocument/formatting")

H.finish()
